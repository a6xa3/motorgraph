# Чужие данные и источники

## Что входит в программу

**Названия кодов ошибок, `Native/dtc.tsv`.** Русские тексты взяты из [OBDScanner](https://github.com/parhipov/OBDScanner) (MIT, Copyright (c) 2026 Pavel Arkhipov). Он собрал их из [dtc-database](https://github.com/Wal33D/dtc-database) (MIT, Copyright (c) 2024 Wal33D (Waleed Judah)) и [OBDex](https://github.com/foerbsnavi/OBDex) (CC0). Список изменён. Стандартные названия сверены с английским списком dtc-database: расхождения в номере цилиндра, датчике и виде неисправности исправлены, спорные строки убраны. Названия кодов GM для датчиков скорости колёс (C0035–C0050) добавлены.

## Откуда взяты запросы к блокам

Код этих проектов в программу не входит.

| Что | Источник |
| --- | --- |
| Ошибки блоков GM (сервис `A9`), адреса блоков | [OBDScanner](https://github.com/parhipov/OBDScanner) (MIT), [gocan](https://github.com/roffe/gocan) (MIT), [UniversalPatcher](https://github.com/joukoy/UniversalPatcher) (GPL-3.0), [OpenOBD](https://github.com/Ohio15/OpenOBD) (MIT) |
| Температура масла и давление в шинах GM | [OBDb](https://github.com/OBDb/Cadillac-Escalade) (CC BY-SA 4.0, OBDb contributors), [OVMS](https://github.com/openvehicles/Open-Vehicle-Monitoring-System-3) (MIT) |
| Обмен по TP 2.0 у Audi | [Mac-VAG-Diagnostic-Tool](https://github.com/Sam-Sanjay-Satish/Mac-VAG-Diagnostic-Tool) (MIT), [Revline](https://github.com/walladanger/Revline) (MIT) |
| Биты кодировок Q3 8U | [vag-coding.net](https://www.vag-coding.net/audi/q3-8u/), [drive2.ru](https://www.drive2.ru/l/457388042135548645/) |

Из UniversalPatcher взяты только сведения о том, какой адрес какому блоку соответствует. Файлы и код не копировались.

Шесть запросов и формул в таблице `values` (`Native/FactoryModules.swift`) взяты из OBDb, © OBDb contributors, [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). Названия переведены, давление пересчитано в бары. Эти строки остаются под той же лицензией.

Пример кодировки в тестах взят из [опубликованного отчёта VCDS](https://forums.ross-tech.com/index.php?threads/21326/).

## MIT License

Copyright (c) 2026 Pavel Arkhipov
Copyright (c) 2024 Wal33D (Waleed Judah)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
