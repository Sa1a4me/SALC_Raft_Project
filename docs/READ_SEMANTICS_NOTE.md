# Уточнение терминологии чтения

Текущий `RaftNode` не задаёт `RaftServerConfigKeys.Read.setOption(...)`. В Apache Ratis 3.3.1 значение по умолчанию — `Read.Option.DEFAULT`. Поэтому текущий `sendReadOnly(...)` нельзя описывать как ReadIndex linearizable read. Для baseline B1 потребуется явно настроить `Read.Option.LINEARIZABLE` и отключить leader lease на сервере до его создания.

Все существующие `results/read-benchmark-*.csv` сохранены без изменений: `read-benchmark-samples.csv`, `read-benchmark-summary.csv`, `read-benchmark-latest-summary.csv`, `read-benchmark-5-run-summary.csv`, а также файлы `read-benchmark-samples-run1..5.csv` и `read-benchmark-summary-run1..5.csv`. Их прежний benchmark подписывал значение в поле `mode` как `linearizable`, хотя сервер использовал `Read.Option.DEFAULT`. Считайте все эти замеры измеренными с `DEFAULT`; они не являются данными baseline B1. CSV-заголовок `mode` сам по себе общий и не ошибочен. Старые заголовки и строки не исправлены, чтобы сохранить исходные результаты.

Точечные исправления формулировок для будущей редакции:

- `README.md`: вместо «Линейное чтение через Ratis `sendReadOnly(...)`» писать «`GET` вызывает Ratis `sendReadOnly(...)`; сервер сейчас использует `Read.Option.DEFAULT` (чтение лидером, не ReadIndex linearizable baseline)».
- `docs/LEASEGUARD.md`: вместо «переходит на линейное чтение» писать «переходит на Ratis `sendReadOnly(...)` с текущей серверной опцией `DEFAULT`; этот fallback не превращает сам путь в линейризуемое ReadIndex-чтение».
- `docs/LEASEGUARD.md`: вместо общего утверждения, что `sendReadOnly(...)` обеспечивает линейризуемость, писать «для linearizable ReadIndex нужно до создания сервера выставить `Read.Option.LINEARIZABLE`; B1 дополнительно отключает leader lease».
- `docs/PDC_REPORT.md`: выражения «обычное линейное чтение», «линейный GET» и аналогичные формулировки о текущем `sendReadOnly(...)` заменить на «`sendReadOnly(...)` при `Read.Option.DEFAULT`»; упоминать линейризуемость только для конфигурации `LINEARIZABLE`, которой данный запуск ещё не использовал.
- `ReadBenchmark.java`: метку `linearizable` в строках CSV и сводке заменить в будущей версии кода на `default_read` (или `ratis_default`); старые CSV не переименовывать и не перезаписывать.
- `ReplicaReadGuard.java`: Javadoc, имя `linearizableFallbacks`, `usedLinearizableFallback` и локальную переменную `linearizableReply` заявляют линейризуемый fallback. Корректная будущая формулировка — «fallback через `sendReadOnly(...)` с настроенной серверной опцией»; в тесте/результате назвать его, например, `usedReadOnlyFallback`. Этот существующий класс и тесты на Stage 2 не менялись.

Тесты `RaftClusterSmokeTest` не имеют названий со словом `linearizable`; они вызывают `sendReadOnly(...)`, а ложные обещания содержатся в текстовых отчётах, старых benchmark labels и именах/комментариях `ReplicaReadGuard`.

