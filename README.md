# TACACS+ integrado ao Active Directory via PAM

Centralize a autenticação e as permissões dos seus equipamentos de rede (switches, roteadores, firewalls) no **Active Directory**, usando o **tac_plus** (TACACS+) em um servidor Linux.

O tac_plus não tem integração nativa com o AD. Este projeto resolve isso com três peças:

- **PAM + SSSD** validam a senha do usuário direto no AD.
- **TACACS+** cuida da autorização (nível de privilégio).
- **Um script agendado** lê os grupos do AD e regenera o `tac_plus.conf` sozinho. Quem entra ou sai de um grupo no AD ganha ou perde o acesso automaticamente.

```
 Usuário ──SSH/Telnet──► Switch/Roteador ──TACACS+ (TCP 49)──► Servidor Linux (tac_plus)
                                                                   │
                                              login = PAM ─────────┤──► SSSD ──► Active Directory
                                                                   │      (senha)
                                    tacacs-ad-sync.sh (timer 10 min)┘──► grupos do AD → tac_plus.conf
```

## Sumário

- [Como funciona](#como-funciona)
- [Pré-requisitos](#pré-requisitos)
- [Instalação](#instalação)
  - [1. Ingressar o servidor no AD](#1-ingressar-o-servidor-no-ad)
  - [2. Instalar o tac_plus](#2-instalar-o-tac_plus)
  - [3. Configurar o PAM](#3-configurar-o-pam)
  - [4. Instalar o script de sincronização](#4-instalar-o-script-de-sincronização)
  - [5. Agendar com systemd timer](#5-agendar-com-systemd-timer)
  - [6. Liberar o firewall](#6-liberar-o-firewall)
  - [7. Configurar os equipamentos](#7-configurar-os-equipamentos)
- [Testes](#testes)
- [Operação do dia a dia](#operação-do-dia-a-dia)
- [Solução de problemas](#solução-de-problemas)
- [Segurança](#segurança)
- [Estrutura do repositório](#estrutura-do-repositório)

## Como funciona

A cada execução, o `tacacs-ad-sync.sh`:

1. Lista os usuários do domínio com `getent passwd`, ignorando contas de máquina (com `$`).
2. Consulta os grupos de cada usuário com `id` e o classifica:

   | Grupo no AD             | Grupo no TACACS+       | Privilégio          |
   |-------------------------|------------------------|---------------------|
   | `tacacs-administrador`  | `tacacs-administrador` | 15                  |
   | `tacacs-leitura`        | `tacacs-leitura`       | 7                   |
   | nenhum dos dois         | `DEFAULT`              | acesso negado       |

3. Gera uma entrada `user = "..." { member = ...; login = PAM }` para cada usuário.
4. Na primeira execução, cria `/etc/tacacs+/grupos_fixos.conf` com os grupos e um grupo `netadmin` para contas locais de contingência. Depois disso, esse arquivo é seu e o script não o sobrescreve.
5. Junta cabeçalho (chave + accounting), grupos fixos e usuários do AD em um novo `tac_plus.conf`.
6. Valida a sintaxe com `tac_plus -P`. Se tiver erro, **mantém a configuração atual**.
7. Se o arquivo mudou, faz backup do anterior e reinicia o `tac_plus`. Se não mudou, não reinicia.

Os nomes dos grupos, os níveis de privilégio e os caminhos ficam em um arquivo de configuração, então não é preciso editar o script.

## Pré-requisitos

- Servidor Linux. Testado em **CentOS 7**. Deve funcionar em RHEL/Rocky/Alma 8 e 9 com pequenos ajustes.
- **tac_plus** com suporte a PAM (versão da Shrubbery, `F4.0.4.x`).
- Acesso ao AD com uma conta que possa ingressar máquinas no domínio.
- DNS do servidor apontando para os controladores de domínio.
- **Relógio sincronizado** com o AD (NTP/chrony). O Kerberos recusa logins com diferença de horário acima de 5 minutos.
- Dois grupos criados no AD: `tacacs-administrador` e `tacacs-leitura` (ou os nomes que você preferir).

## Instalação

Todos os comandos abaixo são executados como **root**. Troque `exemplo.local` pelo seu domínio.

### 1. Ingressar o servidor no AD

```bash
yum install -y realmd sssd oddjob oddjob-mkhomedir adcli samba-common-tools krb5-workstation
# EL8/EL9: dnf install -y ...

realm discover exemplo.local
realm join -U administrador exemplo.local
systemctl enable --now sssd realmd
```

Edite `/etc/sssd/sssd.conf` e acrescente na seção `[domain/exemplo.local]`:

```ini
enumerate = True
```

> Sem `enumerate = True`, o `getent passwd` não lista os usuários do AD e o script não encontra ninguém. Veja o exemplo completo em [`config/sssd.conf.example`](config/sssd.conf.example).

```bash
systemctl restart sssd
id joao.silva@exemplo.local                  # deve mostrar os grupos do AD
getent passwd | grep '@exemplo.local'        # deve listar os usuários
```

### 2. Instalar o tac_plus

Instale o **tac_plus da Shrubbery com suporte a PAM**, pelo pacote da sua distribuição ou compilando o código-fonte. Ao final, confira:

```bash
which tac_plus
tac_plus -v
systemctl status tac_plus
```

> **Debian/Ubuntu:** o pacote `tacacs+` (`apt install tacacs+`) usa outros caminhos: `/etc/tacacs+/tac_plus.conf` e o serviço `tacacs_plus`. Ajuste `TAC_CONF` e `TAC_SERVICE` no arquivo de configuração do script.

### 3. Configurar o PAM

Quando um usuário tem `login = PAM`, o tac_plus usa o serviço PAM `tac_plus`:

```bash
cp config/pam.d/tac_plus /etc/pam.d/tac_plus
```

Ele tenta primeiro uma conta local (`pam_unix`) e depois o AD (`pam_sss`). Assim, as contas locais de contingência continuam funcionando se o AD ficar indisponível.

### 4. Instalar o script de sincronização

```bash
install -m 750 scripts/tacacs-ad-sync.sh /usr/local/bin/tacacs-ad-sync.sh

mkdir -p /etc/tacacs+
install -m 600 config/tacacs-ad-sync.conf.example /etc/tacacs+/tacacs-ad-sync.conf
vi /etc/tacacs+/tacacs-ad-sync.conf      # ajuste AD_DOMAIN, TACACS_KEY e os grupos
```

Faça backup do `tac_plus.conf` atual e rode a primeira sincronização manualmente:

```bash
cp -p /etc/tac_plus.conf /root/tac_plus.conf.antes-da-integracao
/usr/local/bin/tacacs-ad-sync.sh
```

Saída esperada:

```
[tacacs-ad-sync] criando /etc/tacacs+/grupos_fixos.conf com os grupos padrão.
[tacacs-ad-sync] configuração aplicada: 42 usuários (admin: 5, leitura: 12, DEFAULT: 25).
```

Confira o resultado em `/etc/tac_plus.conf`. Há um exemplo do arquivo gerado em [`examples/tac_plus.conf.gerado.example`](examples/tac_plus.conf.gerado.example).

### 5. Agendar com systemd timer

```bash
cp systemd/tacacs-sync.service systemd/tacacs-sync.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now tacacs-sync.timer
systemctl list-timers | grep tacacs-sync
```

O timer roda 1 minuto após o boot e depois a cada 10 minutos. Para mudar o intervalo, altere `OnUnitActiveSec` em `tacacs-sync.timer`.

Para forçar uma sincronização na hora (por exemplo, logo depois de colocar alguém em um grupo no AD):

```bash
sss_cache -E                         # limpa o cache do SSSD
systemctl start tacacs-sync.service
journalctl -u tacacs-sync.service -n 20
```

### 6. Liberar o firewall

```bash
firewall-cmd --permanent --add-port=49/tcp
firewall-cmd --reload
```

Se possível, restrinja a porta 49 apenas à rede de gerência dos equipamentos.

### 7. Configurar os equipamentos

Exemplo para Cisco IOS em [`examples/cisco-ios.txt`](examples/cisco-ios.txt). O usuário faz login no equipamento no mesmo formato que o SSSD usa: `joao.silva@exemplo.local`.

> ⚠️ **Antes de ativar o AAA**, crie um usuário local no equipamento e mantenha uma sessão aberta até confirmar que o login via TACACS+ funciona.

## Testes

```bash
# O servidor está escutando na porta 49?
ss -tlnp | grep :49
nc -zv <ip_do_servidor> 49           # a partir da rede dos equipamentos

# O usuário existe e está no grupo certo?
id joao.silva@exemplo.local
grep -A3 'joao.silva@exemplo.local' /etc/tac_plus.conf

# A senha passa pelo PAM/AD?
su - joao.silva@exemplo.local

# Acompanhar tentativas de login em tempo real
tail -f /var/log/secure /var/log/tac_plus.acct
```

Depois, faça login em um equipamento com um usuário de cada grupo e confira o nível de privilégio (`show privilege` no Cisco).

## Operação do dia a dia

| Quero...                                 | Faço...                                                                 |
|------------------------------------------|-------------------------------------------------------------------------|
| Dar acesso de administrador              | Coloco o usuário no grupo `tacacs-administrador` no AD                  |
| Dar acesso só de leitura                 | Coloco o usuário no grupo `tacacs-leitura` no AD                        |
| Remover acesso                           | Tiro o usuário dos dois grupos (ou desativo a conta no AD)              |
| Aplicar a mudança na hora                | `sss_cache -E && systemctl start tacacs-sync.service`                   |
| Criar grupo/usuário fixo                 | Edito `/etc/tacacs+/grupos_fixos.conf` e rodo a sincronização           |
| Voltar uma configuração anterior         | Copio um arquivo de `/etc/tacacs+/backup/` para `/etc/tac_plus.conf`    |

> Não edite `/etc/tac_plus.conf` à mão: ele é sobrescrito a cada sincronização.

## Solução de problemas

**O script diz "nenhum usuário do domínio encontrado"**
`enumerate = True` está faltando no `sssd.conf`, ou o SSSD está parado. Verifique com `systemctl status sssd` e `getent passwd | grep @exemplo.local`.

**Um usuário novo ou recém-adicionado ao grupo não aparece**
O SSSD guarda os grupos em cache. Limpe o cache e sincronize de novo:
```bash
sss_cache -E && systemctl restart sssd
id usuario@exemplo.local
systemctl start tacacs-sync.service
```

**O usuário aparece no grupo errado**
Rode `id -nG usuario@exemplo.local` e confira o nome exato do grupo. O script aceita `grupo` e `grupo@exemplo.local`. Se o grupo for aninhado (um grupo dentro de outro), confirme que o SSSD está resolvendo a hierarquia.

**O `tac_plus` não sobe depois de editar `grupos_fixos.conf`**
Quase sempre é erro de sintaxe (chave `}` faltando, aspas). Veja onde está o erro:
```bash
journalctl -xe -u tac_plus
tac_plus -P -C /etc/tac_plus.conf
cat -n /etc/tac_plus.conf | less
```
O script já valida a sintaxe antes de aplicar, mas edições manuais no `tac_plus.conf` não passam por essa validação.

**A senha está certa, mas o login falha**
- Confira o relógio: `date` no servidor e no AD (diferença máxima de 5 minutos).
- Veja `/var/log/secure`: lá aparece o motivo da recusa do `pam_sss`.
- Teste fora do TACACS+: `su - usuario@exemplo.local`.
- Confira se a chave (`key`) é idêntica no servidor e no equipamento.

**O equipamento não consegue falar com o servidor**
`nc -zv <ip_do_servidor> 49` a partir de uma máquina na rede do equipamento. Verifique firewall, rotas e se o `tac_plus` está escutando (`ss -tlnp | grep :49`).

## Segurança

- `/etc/tacacs+/tacacs-ad-sync.conf` e `/etc/tac_plus.conf` contêm a chave do TACACS+: mantenha-os com `chmod 600`, dono `root`.
- Use uma chave longa e aleatória, por exemplo `openssl rand -base64 32`.
- Sempre mantenha pelo menos uma conta local de contingência nos equipamentos e no grupo `netadmin`.
- Restrinja a porta 49/TCP à rede de gerência.
- **Nunca** faça commit dos seus arquivos reais de configuração neste repositório (o `.gitignore` já bloqueia os nomes padrão).

## Estrutura do repositório

```
.
├── README.md                              # este manual
├── LICENSE
├── scripts/
│   └── tacacs-ad-sync.sh                  # script de sincronização AD → tac_plus.conf
├── config/
│   ├── tacacs-ad-sync.conf.example        # configuração do script
│   ├── sssd.conf.example                  # exemplo de SSSD com enumerate = True
│   └── pam.d/
│       └── tac_plus                       # serviço PAM usado pelo tac_plus
├── systemd/
│   ├── tacacs-sync.service
│   └── tacacs-sync.timer
└── examples/
    ├── cisco-ios.txt                      # configuração AAA em Cisco IOS
    └── tac_plus.conf.gerado.example       # exemplo do arquivo gerado
```

## Contribuindo

Issues e pull requests são bem-vindos, principalmente:

- exemplos de configuração para outros fabricantes (Juniper, Huawei, MikroTik, Fortinet, Datacom);
- testes em outras distribuições;
- melhorias no mapeamento de grupos (mais níveis, autorização por comando).

## Licença

[MIT](LICENSE)
