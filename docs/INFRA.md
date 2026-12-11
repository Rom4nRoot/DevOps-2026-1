# Инфраструктура как код (Лаб. 7)

Сервер приводится к требуемому состоянию кодом (Ansible) и автоматически проверяется после применения.

## Выбор средства: Ansible

| Критерий | Ansible | Puppet, Chef, Salt |
|---|---|---|
| агент на узле | не нужен, работает по SSH | нужен |
| описание | YAML, читается без обучения | собственные DSL или Ruby |
| чистая машина | достаточно SSH и Python | сначала установка агента |
| проверка до изменений | `--check --diff` | зависит от средства |

## Структура

```
infra/
  ansible.cfg  .ansible-lint  .yamllint  requirements.in  requirements.yml
  site.yml                         # роли: base, docker, firewall, release_host, verify
  playbooks/verify.yml             # только проверки
  roles/<роль>/{defaults,tasks,templates,handlers,meta}
  inventories/
    staging/     hosts.yml  host_vars/stage01.yml  group_vars/all/{vars.yml,vault.yml}
    production/  hosts.yml  host_vars/prod01.yml   group_vars/all/{vars.yml,vault.yml}
  scripts/       vault_pass.sh vault_init.sh lock.sh idempotence.sh
```

| Роль | Что делает |
|---|---|
| `base` | имя узла, пакеты, пользователи и их SSH-ключи, sudo для служебного пользователя, усиление SSH (шаблон) |
| `docker` | репозиторий и пакеты Docker, настройки демона (шаблон), служба включена |
| `firewall` | ufw: политика deny для входящих, правила только из списка окружения |
| `release_host` | пользователь `deploy`, каталоги и права, скрипты выпуска (принадлежат root), ограниченный ключ pipeline, файл настроек выпуска из шаблона |
| `verify` | проверки после настройки (см. ниже) |

## Разделение параметров

| Уровень | Где | Пример |
|---|---|---|
| общие | `roles/*/defaults/main.yml` | список пакетов, лимиты логов Docker |
| окружения | `inventories/<окружение>/group_vars/all/vars.yml` | порт приложения (8080 или 80), правила файрвола, ключи доступа (открытые) |
| узловые | `inventories/<окружение>/host_vars/<узел>.yml` | адрес узла, имя, пользователь подключения |
| секретные | `inventories/<окружение>/group_vars/all/vault.yml` (ansible-vault) | пароли БД, ключ подписи токенов |

Окружений два: `staging` (порт 8080, приложение может быть ещё не развёрнуто) и `production` (порт 80, приложение обязательно).
Параметры окружения переопределяют общие, узловые переопределяют окружения.

## Секреты

В репозитории только зашифрованный `vault.yml`. Пароль хранилища хранится отдельно:

- на вашем компьютере: файл `~/.music-store-vault-staging` (права 600) или переменная `ANSIBLE_VAULT_PASSWORD_STAGING`;
- в CI: секреты GitHub `ANSIBLE_VAULT_PASSWORD_STAGING`, `ANSIBLE_VAULT_PASSWORD_PRODUCTION`;
- закрытый SSH-ключ pipeline: секрет `INFRA_SSH_KEY`.

Создание: `make infra-vault-init INFRA_ENV=staging` (случайные значения, шифрование на месте). Изменение: `make infra-vault-edit`.
Открытый файл на диске не остаётся. Шаблоны секретных файлов выполняются с `no_log: true` и `diff: false`.

## Подготовка чистой машины

Нужна ВМ Debian 13 (только SSH server), пользователь `aurora` с sudo и вход по ключу (`ssh-copy-id aurora@<адрес>`).

1. Ключи: `ssh-keygen -t ed25519 -f ~/.ssh/music_infra -N ""` (для пользователя `ansible`). Открытые ключи впишите в `vars.yml`
   вместо `REPLACE_ME`: `ansible` (ключ `music_infra.pub`), `aurora` (ваш ключ), `release_host_pipeline_public_key` (ключ `music_deploy.pub` из лабы 6).
   Адрес узла: `host_vars/<узел>.yml`.
2. Зафиксируйте версии: `make infra-lock`, затем `make infra-deps`.
3. Секреты: `export ANSIBLE_VAULT_PASSWORD_STAGING='<пароль>'`, затем `make infra-vault-init INFRA_ENV=staging`.
4. Ключ хоста: `ssh-keyscan -t ed25519 <адрес> >> ~/.ssh/known_hosts`.
5. Настройка: `make infra-bootstrap INFRA_ENV=staging` (первый запуск от `aurora`, спросит пароль sudo). Создаётся пользователь `ansible`,
   дальше pipeline работает под ним.

Если на сервере уже есть `.env.release` и база данных с паролями (лаба 6), впишите в `vault.yml` **те же значения**
(`ssh aurora@<адрес> sudo cat /opt/music-store/shared/.env.release`, затем `make infra-vault-edit`): пароли БД
применяются при создании тома, и расхождение сломает подключение приложения.

## Повторный запуск и восстановление

```bash
make infra-check INFRA_ENV=staging        # показать изменения, ничего не меняя (обнаружение дрейфа)
make infra-apply INFRA_ENV=staging        # привести к требуемому состоянию
make infra-idempotence INFRA_ENV=staging  # повторный запуск: changed=0, иначе ошибка со списком задач
```

Демонстрация восстановления вручную изменённой конфигурации (на сервере):

```bash
sudo sed -i 's/^PermitRootLogin no/PermitRootLogin yes/' /etc/ssh/sshd_config.d/10-hardening.conf
sudo sed -i 's/^ACCESS_TOKEN_EXPIRE_MINUTES=.*/ACCESS_TOKEN_EXPIRE_MINUTES=1/' /opt/music-store/shared/.env.release
sudo ufw allow 3306/tcp
```

`make infra-check` покажет расхождения. `make infra-apply` вернёт SSH и файл настроек. Лишнее правило ufw `infra-verify` обнаружит
(«в ufw нет правил, которых нет в требуемом состоянии»), а убирает его
`make infra-apply ARGS="-e firewall_reset=true"` (сброс и повторное применение правил).

## Проверка после настройки

Роль `verify` выполняется в конце `site.yml` и отдельно (`make infra-verify`), ничего не меняет:

- Docker запущен;
- `sshd -T`: вход root и по паролю запрещены;
- ufw включён, входящие запрещены по умолчанию, лишних правил нет;
- лишних открытых портов нет (слушают только SSH и порт приложения);
- если приложение развёрнуто: `/health` отвечает 200, `/version` показывает версию; иначе для `staging` выводится пояснение,
  для `production` (`verify_require_app: true`) это ошибка.

## Pipeline

Файл `.github/workflows/infra.yml`:

| Событие | Что происходит |
|---|---|
| Pull Request с изменениями `infra/` | `infra-lint` в Docker-in-Docker: yamllint, ansible-lint, проверка синтаксиса, политика |
| слияние в `main` | lint, затем на staging: `--check --diff`, применение, проверка идемпотентности, проверка состояния |
| запуск вручную | окружение (staging или production) и режим (check или apply); production требует подтверждения окружения |

Для pipeline нужны: секрет `INFRA_SSH_KEY`, переменная `INFRA_KNOWN_HOSTS` (вывод `ssh-keyscan -t ed25519 <адрес>`),
секреты `ANSIBLE_VAULT_PASSWORD_STAGING` и `ANSIBLE_VAULT_PASSWORD_PRODUCTION`. Для production создайте окружение `production`
с обязательными рецензентами и ограничением веткой main.

## Требования к инфраструктурному коду (п. 12)

Проверяет `scripts/check_infra_policy.py` (входит в `make policy` и `make infra-lint`):

- **нет лишних портов:** правила файрвола только из списка (22, 80, 443, 8080), у каждого ограничен источник;
- **минимальные права:** нет подключения под root, шаблон sshd запрещает вход root и по паролю, секретные файлы 0600;
- **нет необъяснимых shell-команд:** `shell`, `command`, `raw`, `script` только с `# justified:` и `changed_when`;
- **повторяемость:** версии Ansible и коллекций зафиксированы, `ansible-lint` без исключений, не менее двух окружений;
- **нет открытых секретов:** значения секретов только через `vault_*`, `vault.yml` только зашифрованный, закрытых ключей нет.

## Защита критических файлов (п. 13)

`.github/CODEOWNERS` требует отзыва другого участника для `infra/` (роли, шаблоны, окружения, `vault.yml`, настройки анализаторов),
`scripts/check_infra_policy.py` и `.github/workflows/infra.yml`; изменения видны в сводке `guard` как критические.

## Ограничения

- Ansible не удаляет то, чего нет в коде (лишние SSH-ключи, пакеты). Лишние правила ufw обнаруживаются проверкой и сбрасываются явно.
- `ansible` получает полный sudo: без него нельзя настроить систему. Риск ограничен ключом, который хранится только в секрете,
  отсутствием пароля и тем, что вход разрешён лишь пользователям из `base_sshd_allow_users`.
- Версии Ansible и коллекций проверьте после `make infra-lock`: если `ansible-lint` на новой версии выдаст замечания, пришлите вывод.
