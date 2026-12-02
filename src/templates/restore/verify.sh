archive_members_safe() {
  # разбирать только метаданные，Не обращаться к цели символьной ссылки。проверка после полного построения таблицы，Избежать зависимости архива от порядка элементов
  # или совпадение путей，Распаковщик пишет дерево целей по symlink。gzip распаковать и просканировать один раз。
  python3 - "$1" "${2:-}" <<'ARCHIVE_PY'
import gzip
import sys
import tarfile
import zlib


def archive_path(raw):
    parts = raw.split("/")
    if raw.startswith("/") or ".." in parts or "\0" in raw:
        raise ValueError("Отклонять абсолютные или выходящие за границы пути членов архива：" + repr(raw))
    return "/".join(part for part in parts if part not in ("", "."))


try:
    prefix = archive_path(sys.argv[2])
    members = {}

    def scoped_path(raw):
        name = archive_path(raw)
        if prefix and name != prefix and not name.startswith(prefix + "/"):
            raise ValueError("Элемент архива выходит за пределы bind-пути：" + repr(raw))
        return name

    with gzip.open(sys.argv[1], "rb") as compressed:
        with tarfile.open(fileobj=compressed, mode="r:") as archive:
            for member in archive:
                name = scoped_path(member.name)
                if member.size < 0:
                    raise ValueError("Длина элемента архива не может быть отрицательной：" + repr(name))
                if member.isdir():
                    kind, target = "dir", ""
                elif member.issym():
                    # абсолютный、внешний、Висячие и даже циклические symlink сохранять как есть；без разыменования ссылки。
                    if not member.linkname or "\0" in member.linkname:
                        raise ValueError("Цель symlink пуста или содержит нулевой байт：" + repr(name))
                    kind, target = "symlink", member.linkname
                elif member.islnk():
                    kind, target = "hardlink", scoped_path(member.linkname)
                elif member.isreg() and member.sparse is None:
                    kind, target = "file", ""
                elif member.isfifo():
                    kind, target = "fifo", ""
                else:
                    raise ValueError("Неподдерживаемый тип элемента архива（устройство или разрежённый формат）：" + repr(name))
                if not name and kind != "dir":
                    raise ValueError("Корень архива должен быть каталогом")
                if name in members and not (kind == members[name][0] == "dir"):
                    raise ValueError("Отклонять дубликаты или членов архива с другим типом：" + repr(name))
                members[name] = (kind, target)
                # Оставить только данные, нужные для проверки безопасности，не кэшировать полностью повторно TarInfo объект。
                archive.members.clear()
            # tar Остановиться на конечном блоке， но  gzip контрольная сумма в конце потока；обязательно дочитать конец。
            # Одновременно отклонять случай, когда после конца блока скрыт ещё один tar или ненулевая запись，устранить неоднозначность парсера。
            compressed.seek(archive.offset)
            while True:
                padding = compressed.read(1024 * 1024)
                if not padding:
                    break
                if padding.strip(b"\0"):
                    raise ValueError("После маркера конца архива есть лишние данные")

    for name in members:
        parent = name.rpartition("/")[0]
        while parent:
            if parent in members and members[parent][0] != "dir":
                raise ValueError("Отклонять запись через symlink или не-каталог：%r（родительский путь：%r）" % (name, parent))
            parent = parent.rpartition("/")[0]

    # Жёсткая ссылка обращается к цели inode，В отличие от symlink, хранящего только целевую строку。
    # Разрешить внутренние цепочки жёстких ссылок，Но в итоге должен указывать на обычный файл внутри того же архива。
    resolved = {name for name, (kind, _) in members.items() if kind == "file"}
    for name, (kind, _) in members.items():
        if kind != "hardlink":
            continue
        current, chain = name, set()
        while current not in resolved:
            if current in chain:
                raise ValueError("отклонить циклические жёсткие ссылки：" + repr(name))
            chain.add(current)
            node = members.get(current)
            if node is None or node[0] != "hardlink":
                raise ValueError("Hard link должен указывать на обычный файл внутри архива：%r -> %r" % (name, current))
            current = node[1]
        resolved.update(chain)

    if prefix and (prefix not in members or members[prefix][0] not in ("dir", "file")):
        raise ValueError("Корень bind-пути должен быть обычным файлом или каталогом：" + repr(prefix))
except (OSError, EOFError, ValueError, tarfile.TarError, zlib.error) as error:
    print("префлайт архива не пройден：%s：%s" % (sys.argv[1], error), file=sys.stderr)
    sys.exit(1)
ARCHIVE_PY
}

archive_normalized_stream() {
  # Только для архива с завершённым структурным префлайтом。Python  и  BusyBox   PAX/GNU заголовка расширения
  # приоритет、size поля различаются；Не отдавать исходный заголовок второму парсеру。использовать один и тот же
  # tarfile Парсер формирует однозначный GNU tar поток，Затем изолированный контейнер сохранит права и владельца。
  python3 - "$1" <<'STREAM_PY'
import copy
import posixpath
import sys
import tarfile

try:
    with tarfile.open(sys.argv[1], "r:gz") as source:
        with tarfile.open(fileobj=sys.stdout.buffer, mode="w|", format=tarfile.GNU_FORMAT,
                          copybufsize=1024 * 1024) as output:
            for original in source:
                member = copy.copy(original)
                member.name = posixpath.normpath(member.name)
                member.pax_headers = {}
                if member.islnk():
                    member.linkname = posixpath.normpath(member.linkname)
                elif not member.issym():
                    # BusyBox будет включать linkname Нулевой обычный файл ошибочно принят за hard link。
                    member.linkname = ""
                if member.isreg():
                    member.type = tarfile.REGTYPE
                    with source.extractfile(original) as payload:
                        output.addfile(member, payload)
                else:
                    member.size = 0
                    output.addfile(member)
                source.members.clear()
except (OSError, EOFError, ValueError, tarfile.TarError) as error:
    print("не удалось прочитать архив：%s" % error, file=sys.stderr)
    sys.exit(1)
STREAM_PY
}
