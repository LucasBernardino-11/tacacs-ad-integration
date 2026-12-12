#!/usr/bin/env bash
#
# tacacs-ad-sync.sh
#
# Sincroniza usuários do Active Directory (via SSSD) com o tac_plus (TACACS+).
#
# Fluxo:
#   1. Lê os usuários do domínio AD com `getent passwd` (requer SSSD com enumerate = True)
#   2. Classifica cada usuário pelo grupo do AD (administrador / leitura / DEFAULT)
#   3. Gera uma entrada `user = ... { member = ...; login = PAM }` para cada um
#   4. Junta cabeçalho + grupos fixos + usuários em um novo tac_plus.conf
#   5. Valida a sintaxe, faz backup do arquivo atual e reinicia o serviço
#      somente se houve alteração
#
# A autenticação (senha) é feita pelo PAM direto no AD. Este script só cuida
# da AUTORIZAÇÃO (qual grupo/privilégio cada usuário recebe).
#
# Licença: MIT

set -euo pipefail

CONF_FILE="${CONF_FILE:-/etc/tacacs+/tacacs-ad-sync.conf}"

log() { echo "[tacacs-ad-sync] $*"; }
die() { echo "[tacacs-ad-sync] ERRO: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "execute como root."
[ -r "$CONF_FILE" ] || die "arquivo de configuração não encontrado: $CONF_FILE"

# shellcheck source=/dev/null
. "$CONF_FILE"

# ---- Valores padrão (podem ser sobrescritos no arquivo de configuração) ----
: "${AD_DOMAIN:?defina AD_DOMAIN em $CONF_FILE}"
: "${TACACS_KEY:?defina TACACS_KEY em $CONF_FILE}"
ADMIN_GROUP="${ADMIN_GROUP:-tacacs-administrador}"
READ_GROUP="${READ_GROUP:-tacacs-leitura}"
ADMIN_PRIV="${ADMIN_PRIV:-15}"
READ_PRIV="${READ_PRIV:-7}"
INCLUDE_DEFAULT_USERS="${INCLUDE_DEFAULT_USERS:-yes}"
TAC_CONF="${TAC_CONF:-/etc/tac_plus.conf}"
TAC_DIR="${TAC_DIR:-/etc/tacacs+}"
FIXED_GROUPS_FILE="${FIXED_GROUPS_FILE:-$TAC_DIR/grupos_fixos.conf}"
ACCT_FILE="${ACCT_FILE:-/var/log/tac_plus.acct}"
TAC_SERVICE="${TAC_SERVICE:-tac_plus}"
TAC_BIN="${TAC_BIN:-$(command -v tac_plus || true)}"
BACKUP_KEEP="${BACKUP_KEEP:-10}"

DOMAIN_LC="$(echo "$AD_DOMAIN" | tr '[:upper:]' '[:lower:]')"

# Evita duas execuções ao mesmo tempo (timer + execução manual)
exec 9>/run/tacacs-ad-sync.lock
flock -n 9 || die "outra sincronização já está em andamento."

# ---- 1. Diretório de configuração e arquivos temporários ----
mkdir -p "$TAC_DIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
USERS_FILE="$WORK/usuarios.conf"
NEW_CONF="$WORK/tac_plus.conf"
: > "$USERS_FILE"

# Verifica se o usuário pertence a um grupo (aceita "grupo" ou "grupo@dominio")
pertence_ao_grupo() {
    local grupos="$1" grupo="$2"
    grupos="$(echo "$grupos" | tr '[:upper:]' '[:lower:]')"
    grupo="$(echo "$grupo" | tr '[:upper:]' '[:lower:]')"
    echo " $grupos " | grep -qE " ${grupo}(@${DOMAIN_LC})? "
}

# ---- 2/3/4. Coleta, classificação e geração das entradas ----
total=0; admins=0; leitura=0; default=0

while IFS= read -r usuario; do
    [ -n "$usuario" ] || continue

    grupos="$(id -nG "$usuario" 2>/dev/null || true)"
    if [ -z "$grupos" ]; then
        log "aviso: não foi possível ler os grupos de '$usuario', ignorando."
        continue
    fi

    if pertence_ao_grupo "$grupos" "$ADMIN_GROUP"; then
        grupo_tacacs="$ADMIN_GROUP"; admins=$((admins + 1))
    elif pertence_ao_grupo "$grupos" "$READ_GROUP"; then
        grupo_tacacs="$READ_GROUP"; leitura=$((leitura + 1))
    else
        [ "$INCLUDE_DEFAULT_USERS" = "yes" ] || continue
        grupo_tacacs="DEFAULT"; default=$((default + 1))
    fi

    cat >> "$USERS_FILE" <<EOF
user = "$usuario" {
    member = $grupo_tacacs
    login = PAM
}

EOF
    total=$((total + 1))
done < <(
    getent passwd \
        | cut -d: -f1 \
        | awk -v d="@${DOMAIN_LC}" 'index(tolower($0), d) && $0 !~ /\$/' \
        | sort -u
)

if [ "$total" -eq 0 ]; then
    die "nenhum usuário do domínio $AD_DOMAIN encontrado. Verifique o SSSD (enumerate = True) e 'getent passwd'. Nada foi alterado."
fi

# ---- 5. Arquivo de grupos fixos (criado só na primeira execução) ----
if [ ! -f "$FIXED_GROUPS_FILE" ]; then
    log "criando $FIXED_GROUPS_FILE com os grupos padrão."
    cat > "$FIXED_GROUPS_FILE" <<EOF
# Grupos e usuários fixos do TACACS+.
# Este arquivo NÃO é sobrescrito pela sincronização: edite à vontade.

group = $ADMIN_GROUP {
    default service = permit
    service = exec {
        priv-lvl = $ADMIN_PRIV
    }
}

group = $READ_GROUP {
    default service = permit
    service = exec {
        priv-lvl = $READ_PRIV
    }
}

# Usuários do AD fora dos grupos acima caem aqui e não recebem acesso.
group = DEFAULT {
    default service = deny
}

# Grupo para contas locais de infraestrutura (contingência caso o AD caia)
group = netadmin {
    default service = permit
    service = exec {
        priv-lvl = 15
    }
}

# Exemplo de usuário local (conta existente no Linux, autenticada via pam_unix):
# user = "netadmin" {
#     member = netadmin
#     login = PAM
# }
EOF
    chmod 600 "$FIXED_GROUPS_FILE"
fi

# ---- 6. Monta o tac_plus.conf final ----
{
    echo "# ARQUIVO GERADO AUTOMATICAMENTE por tacacs-ad-sync.sh em $(date '+%F %T')"
    echo "# Não edite à mão: altere $FIXED_GROUPS_FILE ou $CONF_FILE"
    echo
    echo "key = \"$TACACS_KEY\""
    echo "accounting file = $ACCT_FILE"
    echo
    cat "$FIXED_GROUPS_FILE"
    echo
    echo "# ---- Usuários do Active Directory ($AD_DOMAIN) ----"
    echo
    cat "$USERS_FILE"
} > "$NEW_CONF"

# Valida a sintaxe antes de aplicar (tac_plus -P = só faz o parse e sai)
if [ -n "$TAC_BIN" ]; then
    if ! "$TAC_BIN" -P -C "$NEW_CONF" >"$WORK/parse.log" 2>&1; then
        cat "$WORK/parse.log" >&2
        die "o arquivo gerado tem erro de sintaxe. A configuração atual foi mantida."
    fi
else
    log "aviso: binário tac_plus não encontrado, pulando validação de sintaxe."
fi

# ---- 7. Aplica somente se mudou ----
if [ -f "$TAC_CONF" ] && cmp -s <(grep -v '^# ARQUIVO GERADO' "$TAC_CONF") <(grep -v '^# ARQUIVO GERADO' "$NEW_CONF"); then
    log "sem alterações ($total usuários). Serviço não reiniciado."
    exit 0
fi

if [ -f "$TAC_CONF" ]; then
    mkdir -p "$TAC_DIR/backup"
    cp -p "$TAC_CONF" "$TAC_DIR/backup/tac_plus.conf.$(date +%Y%m%d-%H%M%S)"
    # mantém só os backups mais recentes
    ls -1t "$TAC_DIR"/backup/tac_plus.conf.* 2>/dev/null | tail -n +"$((BACKUP_KEEP + 1))" | xargs -r rm -f
fi

install -m 600 -o root -g root "$NEW_CONF" "$TAC_CONF"
systemctl restart "$TAC_SERVICE"

log "configuração aplicada: $total usuários (admin: $admins, leitura: $leitura, DEFAULT: $default)."
