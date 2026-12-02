# Сборка с MTProto proxy FakeTLS для ТГ



**EU VPS**
```
bash -c "$(curl -sL https://raw.githubusercontent.com/EtoDets/AutoXRAY/main/autoXRAY2-2.6.1.sh)" -- ДОМЕН.com
```

**RU VPS**
```
bash -c "$(curl -sL https://raw.githubusercontent.com/EtoDets/AutoXRAY/main/bridgeTLSxhttp_1.4.1_without_vlessRoute.sh)" -- ДОМЕН.com "vless://xhttp"
```
---

### [Geodata](./geodata/README.md)
### [DNSCrypt-proxy](./dnscrypt-proxy/README.md)

---
---
---

**Основной скрипт для EU-VPS**
```
bash -c "$(curl -sL https://raw.githubusercontent.com/EtoDets/AutoXRAY/main/autoXRAY_telemt-EU_v1.sh)" -- поддомен1.Домен.Ком
```

_Всех дольше будут работать каскадные варианты подключения._

**Для моста RU-VPS**
```
bash -c "$(curl -sL https://raw.githubusercontent.com/EtoDets/AutoXRAY/main/autoXRAYselfRUbrEUxhttp_telemt-RU_v2.sh)" -- поддомен2.Домен.Ком "vless://xhttp"
```

Также теперь можно использовать несколько xhttp конфигов, все они будут добавлены в мост.


 -- поддомен2.Домен.Ком "vless://xhttp1" "vless://xhttp2" "vless://xhttp3"

## Как удалить Telemt
```
bash -c "$(curl -sL https://raw.githubusercontent.com/EtoDets/AutoXRAY/main/Tools/uninsall_telemt.sh)"
```

**Принцип работы**

_443 Xray -> MTProto Telemt -> Сайт заглушка_

_Конфигурация_: `/etc/telemt/telemt.toml`

## Uninstall
```
bash -c "$(curl -sL https://raw.githubusercontent.com/EtoDets/AutoXRAY/main/Tools/uninstall.sh)"
```

---
---
---

### Автор - https://github.com/xVRVx/autoXRAY