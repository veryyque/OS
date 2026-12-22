# HTTP-Proxy
Реализуйте многопоточный кэширующий HTTP-proxy (версия HTTP 1.0). Прокси
должен принимать соединения на 80 порту и возвращать данные из кэша. В случае
если для запроса нет записей в кэше, то должен быть создан отдельный поток,
который загрузит в кэш требуемые данные. Данные должны пересылаться клиенту как
только они начали появляться в кэше.

## Тестирование
В 1 терминале: 
```bash 
make
./proxy
```

В другом терминале: 
```bash 
curl -v --http1.0 --noproxy "" -x http://127.0.0.1:80 http://example.com/
curl --http1.0 --noproxy "" -x http://127.0.0.1:80 -o /dev/null http://releases.ubuntu.com/22.04/ubuntu-22.04.5-live-server-amd64.iso
```

Для проверки работы кэша дважды запустить команду curl - обратить внимание на логи CASH HIT / CASH MISS

## Приятный бонус - мини MacOS приложение для удобства тестирования
```bash
cd "$HOME/Desktop/OPERATION_SYST/5_sem/task3"
make
cd ProxyApp
swift run ProxyApp
```

Запуск 500 клиентов одновременно с терминала
```
for i in {1..500}; do
    curl --http1.0 --noproxy "" -x http://127.0.0.1:80 \
        -sS -o /dev/null \
        http://releases.ubuntu.com/22.04/ubuntu-22.04.5-live-server-amd64.iso &
done
wait
```

```
curl --http1.0 --noproxy "" \
    -x http://127.0.0.1:80 \
    -o /dev/null \
    http://releases.ubuntu.com/22.04/ubuntu-22.04.5-live-server-amd64.iso
```