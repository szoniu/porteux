# PorteuX TUI Installer

Interaktywny instalator TUI (Terminal User Interface) dla [PorteuX](https://github.com/porteux/porteux) — lekkiej, modularnej dystrybucji Linuksa opartej na Slackware.

## Czym jest PorteuX?

PorteuX to szybka, modularna i przenośna dystrybucja oparta na Slackware current (rolling). System składa się z modułów squashfs (.xzm) nakładanych warstwami przez AUFS:

- **Superszybki** — LXQt bootuje w ~3 sekundy
- **Modularny** — system = zestaw modułów .xzm, aktywowanych/deaktywowanych w locie
- **Przenośny** — uruchom z USB, SSD, a nawet z RAM (Copy to RAM)
- **Opcjonalnie niezmienny** — tryb "Always Fresh" resetuje system przy każdym restarcie
- **8 wariantów desktopowych** — KDE, Xfce, LXQt, Cinnamon, MATE, GNOME, LXDE, COSMIC

## Wymagania

- **Komputer** z procesorem x86-64 (SSE4.2)
- **Pamięć RAM**: 2+ GB (4+ GB dla Copy to RAM)
- **Dysk**: 4+ GB wolnego miejsca
- **Internet** (do pobrania ISO)
- **Bootowalny pendrive** z dowolnym Linux Live ISO (do uruchomienia instalatora). Na nośniku bez `xz` (np. Void base) zabraknie w systemie paczek `iso-codes`, `sound-theme-freedesktop` i `gnome-keyring`; instalator pyta o to przed podziałem dysku i przypomina na końcu
- **UEFI** lub **BIOS** (w trybie BIOS PorteuX zajmuje cały dysk; obok innego systemu instaluje się tylko w UEFI)

## Szybki start

```bash
# 1. Uruchom dowolne Live ISO z dostępem do internetu
# 2. Sklonuj repozytorium
git clone https://github.com/szoniu/porteux.git
cd porteux

# 3. Uruchom instalator jako root
sudo ./install.sh
```

### Masz na tym komputerze inny system?

Nośnik PorteuX montuje przy starcie **wszystkie dyski do zapisu**, zanim ruszy instalator. Zahibernowany system (także Windows z włączonym „Szybkim uruchamianiem") może po wybudzeniu uszkodzić swoje pliki. Dlatego:

- wyłącz pozostałe systemy do końca, zamiast je hibernować, **albo**
- dopisz do parametrów startu nośnika `nohd from=LABEL:PorteuX` (pendrive) lub samo `nohd` (płyta). W menu GRUB-a: `e`, koniec wiersza `linux`, potem Ctrl+X.

`noauto` nie wystarcza, pierwszy etap startu go nie sprawdza. Dyski do odczytu ogląda już instalator, a on niczego na nich nie zapisuje.

Zainstalowany PorteuX robi to samo przy każdym starcie. Gdy instalator widzi obok inny system, dopisuje mu `nohd from=UUID:…`: cudze dyski nie pojawiają się wtedy same w `/mnt`, montujesz je ręcznie albo z menedżera plików. Partycje samego PorteuX są tam, gdzie zawsze (`/usr/local/sbin/porteux-own-disks`), a jego partycję wymiany włącza `/usr/local/sbin/porteux-swap-partition`. Żeby wrócić do dawnego zachowania, usuń oba parametry z `boot/grub/grub.cfg` i `boot/porteux/porteux.cfg` na partycji EFI.

## Tryby uruchomienia

```bash
./install.sh              # Pełna instalacja (wizard + instalacja)
./install.sh --configure  # Tylko konfiguracja (generuje plik .conf)
./install.sh --install    # Tylko instalacja (z istniejącym .conf; cudzy albo zapisany po su: --config PLIK)
./install.sh --resume     # Wznów przerwaną instalację
./install.sh --dry-run    # Symulacja (bez destrukcyjnych operacji)
```

### Opcje

| Opcja | Opis |
|---|---|
| `--config FILE` | Użyj podanego pliku konfiguracji |
| `--dry-run` | Symulacja bez destrukcyjnych operacji; działa też obok trwającej instalacji, z logiem `/tmp/porteux-installer-dry-run.log` |
| `--force` | Kontynuuj mimo nieudanych sprawdzeń |
| `--non-interactive` | Przerwij przy błędzie (bez menu naprawczego) |

## Ekrany TUI (17 kroków)

1. **Witaj** — sprawdzenie wymagań (root, sieć, EFI/BIOS)
2. **Preset** — załaduj zapisaną konfigurację lub zacznij od nowa
3. **Sprzęt** — automatyczna detekcja CPU, GPU, dysków, peryferiów
4. **Dysk** — wybór dysku docelowego, schemat partycji (auto/dual-boot/manual)
5. **System plików** — ext4 (zalecany), FAT32 ([kiedy warto](#fat32-kiedy-warto-a-kiedy-lepiej-ext4)), btrfs (bez subwolumenów, bo initrd PorteuX ich nie szuka), XFS
6. **Swap** — brak, partycja (nie przy dual-boocie), plik (nie na FAT32)
7. **Desktop** — 8 wariantów: KDE, Xfce, LXQt, Cinnamon, MATE, GNOME, LXDE, COSMIC
8. **GPU** — konfiguracja sterowników, opcjonalny moduł NVIDIA
9. **Serwer graficzny** — auto / Wayland / X11 (COSMIC tylko Wayland; XFCE/MATE/Cinnamon/LXDE tylko X11)
10. **Persystencja** — persistent (zmiany zachowane) / immutable (zawsze świeży); na FAT32 także rozmiar pliku ze zmianami
11. **Tryb boot** — normalny, Copy to RAM, Always Fresh, tekst
12. **Moduły** — opcjonalne moduły: devel, multilanguage, multilib
13. **Sieć** — hostname
14. **Lokalizacja** — strefa czasowa, locale, keymap
15. **Użytkownicy** — hasło root, konto użytkownika
16. **Preset** — opcjonalny zapis konfiguracji
17. **Podsumowanie** — przegląd + potwierdzenie YES + odliczanie

## Fazy instalacji

| # | Faza | Opis |
|---|---|---|
| 1 | Preflight | Sprawdzenie wymagań systemowych |
| 2 | Dyski | Partycjonowanie (sfdisk), formatowanie, montowanie |
| 3 | ISO download | Pobranie PorteuX ISO dla wybranego desktopu |
| 4 | ISO verify | Weryfikacja SHA256 (jeśli dostępna) |
| 5 | ISO extract | Ekstrakcja zawartości ISO na partycję |
| 6 | Bootloader | z ISO PorteuX: GRUB od wydania 3.0, wcześniej syslinux. Tryb BIOS: tylko cały dysk, tablica MS-DOS |
| 7 | Persystencja | Konfiguracja katalogu zmian AUFS |
| 8 | Moduły | Pobranie opcjonalnych modułów .xzm |
| 9 | System | Hostname, timezone, locale, keymap |
| 10 | Użytkownicy | Skrypt first-boot z konfiguracją kont |
| 11 | Finalizacja | Weryfikacja modułów, sync, cleanup |

## Detekcja sprzętu

Instalator automatycznie wykrywa:
- **CPU** — producent, model, liczba rdzeni
- **GPU** — NVIDIA/AMD/Intel, hybrid GPU (iGPU+dGPU), zalecany sterownik
- **Dyski** — SATA, NVMe, USB, rozmiar, model
- **Peryferia** — Bluetooth, czytnik linii papilarnych, Thunderbolt, sensory IIO, kamera, WWAN
- **Zainstalowane OS** — Windows, Linux (wykrywanie ESP + partycji)
- **ASUS ROG** — laptopy ROG/TUF
- **Microsoft Surface** — detekcja modelu via DMI

## Dual-boot

Instalator wspiera dual-boot z Windows i innymi systemami Linux:
- Automatyczna detekcja zainstalowanych systemów
- Współdzielenie istniejącego ESP (nigdy nie formatuje)
- Wizard kurczenia partycji (NTFS, ext4, btrfs)
  **Przed zmniejszaniem zrób kopię danych.** Zmniejszanie przenosi pliki, a przerwane w trakcie (brak prądu) może je uszkodzić, przede wszystkim na NTFS. Windowsa bezpieczniej zmniejszyć w nim samym (Zarządzanie dyskami) i dać instalatorowi wolne miejsce; partycji z BitLockerem inaczej się nie da.
- Nowa partycja root tworzona w wolnym miejscu i wykrywana po `sfdisk --append` (nigdy nie zgaduje numeru → nie sformatuje cudzej partycji)
- Osobny wpis bootowania UEFI dla PorteuX (własny program rozruchowy z ISO) — system wybierasz z menu boot firmware
  (nośnik PorteuX 3.0 nie ma `efibootmgr`, instalator ma własny w `data/`; gdy wpisu nie da się zrobić, mówi o tym na końcu i dysk wybierasz w menu boot sam)

## Persystencja w PorteuX

PorteuX używa AUFS (Another Union File System) do nakładania warstw:

| Tryb | Parametr boot | Opis |
|---|---|---|
| **Persistent** | `changes=/porteux` | Zmiany zapisywane na bieżąco na dysk (PorteuX tworzy podkatalog `changes/` w `/porteux`) — to wpisuje instalator |
| **Persistent na FAT32** | `changes=/porteux/changes.dat` | To samo, tylko zmiany leżą w jednym pliku o stałym rozmiarze |
| **Persistent (live)** | `changes=EXIT:/porteux` | Upstreamowy tryb dla USB: zmiany w RAM, zrzut na dysk dopiero przy czystym zamknięciu |
| **Immutable** | `baseonly norootcopy` | Świeży system po każdym restarcie (etykiety `fresh` / `text-fresh`) |
| **Copy to RAM** | `copy2ram` | Cała baza kopiowana do RAM. **To NIE jest tryb persystencji** — trzeba go łączyć z `changes=`, inaczej sesja wstaje bez Twojej warstwy |

> **Warstwa `changes` to cała Twoja konfiguracja.** Konta i hasła (skrypt first-boot), hostname, locale, `sudoers`/polkit dla `wheel`, autologin i helper `porteux-update-modules` leżą w `/porteux/changes` (na FAT32 w pliku `/porteux/changes.dat`). Etykieta bootowa **bez** `changes=` startuje system, w którym nic z tego nie istnieje — root wraca do fabrycznego `toor`, a helper „nie istnieje". Instalator wpisuje dlatego `changes=` do **każdej** etykiety poza `fresh`/`text-fresh`. Instalacja zrobiona wcześniejszą wersją instalatora ma go tylko na etykiecie domyślnej — naprawia to `porteux-update-modules --fix-persistence`.

## Hibernacja (uśpienie na dysk)

Działa tylko z partycją wymiany na dysku wewnętrznym (NVMe albo SATA), który instalator sam podzielił w całości. Instalator podaje wtedy jądru, gdzie szukać zapisanej sesji (`resume=PARTUUID=...` w każdej pozycji menu). Rozmiar partycji wybierz nie mniejszy niż pamięć komputera. Po aktualizacji bazy (`--upgrade-base`) najpierw uruchom komputer ponownie: nowe jądro nie wczyta sesji zapisanej przez stare. Uśpionego PorteuX nie zmieniaj z zewnątrz: zanim uruchomisz nośnik albo inny system, wyłącz go normalnie.

W każdym innym układzie (plik wymiany, brak wymiany, podział ręczny, dysk USB, karta, eMMC) w menu stoi `noresume` i pulpit hibernacji nie proponuje. Przy podziale ręcznym partycja wymiany może należeć też do innego systemu i mieć na sobie jego uśpioną sesję, a PorteuX jej nie rusza. Jądro PorteuX szuka sesji samo, zaraz po starcie, a dysku USB wtedy jeszcze nie widzi. Uśpienia do pamięci to nie dotyczy.

**PorteuX z partycją wymiany zainstalowany przed 01.01.2027 proponuje hibernację, ale po niej startuje od zera, traci otwartą sesję i przestaje używać wymiany.** Żeby to wyłączyć, na partycji EFI w pliku `boot/porteux/porteux.cfg` (do wersji 2.9 `boot/syslinux/porteux.cfg`) dopisz `noresume` na końcu każdej linii `APPEND` i zrestartuj komputer.

## FAT32: kiedy warto, a kiedy lepiej ext4

**FAT32 bierz tylko wtedy, gdy pendrive z PorteuX ma być też zwykłym nośnikiem plików w Windows albo na Macu.** W każdym innym przypadku lepsze jest ext4.

| | ext4 | FAT32 |
|---|---|---|
| Zmiany | katalog, rośnie razem z danymi aż do końca dysku | jeden plik `/porteux/changes.dat`, od 512 do 4095 MiB, rozmiar wybierasz przy instalacji |
| Prawa do plików | są | **nie ma ich wcale**: każdy użytkownik tego systemu i każdy, kto weźmie pendrive do ręki, może przeczytać i zmienić wszystko, razem z hasłami w `changes.dat` |
| Największy plik na partycji | bez praktycznego limitu | tuż poniżej 4 GiB |
| Odcięcie prądu | dziennik chroni całą partycję | dziennik chroni to, co jest w `changes.dat`; plik kopiowany w tej chwili obok niego może się uszkodzić |
| Plik wymiany | tak | nie, tylko partycja wymiany |

W `changes.dat` muszą się zmieścić ustawienia, doinstalowane programy i cały katalog domowy. Duże pliki trzymaj obok, wprost na pendrivie: w systemie jest pod `/mnt/<partycja>`. Instalator zapisuje od razu cały plik, więc na wolnym pendrivie trwa to kilka minut.

**Gdy plik się zapełni,** programy zgłaszają brak miejsca, ale system nadal się uruchamia, a po skasowaniu czegoś wszystko wraca do normy. Ile zostało: `df -h /mnt/live/memory/changes`.

**Powiększenie pliku** (PorteuX 3.0) robisz z innego systemu live, gdy PorteuX nie działa z tego pendrive'a. `+1000M` to tyle ile dokładasz, a całość nie może przekroczyć 4095 MiB. Plus jest ważny: bez niego podajesz nowy rozmiar, a mniejszy od obecnego obcina plik i niszczy dane.

```bash
cd /mnt/<partycja>/porteux
truncate -s +1000M changes.dat
e2fsck -f changes.dat
resize2fs changes.dat
```

PorteuX 2.x ma w tym pliku xfs zamiast ext4, bo jądro 2.9 nie przyjmuje tam ext4. Do instalacji 2.x na FAT32 system live musi mieć `mkfs.xfs`.

## Moduły opcjonalne

| Moduł | Opis |
|---|---|
| `05-devel` | Narzędzia developerskie (GCC, make, git, cmake) |
| `08-multilanguage` | Wsparcie wielu języków (dane locale) |
| `0050-multilib-lite` | Biblioteki 32-bitowe (kompatybilność) |
| `nvidia-driver` | Sterowniki NVIDIA (własnościowe) |

Moduły **wybrane w kreatorze** instalator kładzie do `/porteux/modules/`, skąd ładują się **automatycznie przy każdym starcie** — nic nie trzeba aktywować. Katalog `/porteux/optional/` to miejsce na moduły „odstawione": nie ładują się same, uruchamia je `activate <moduł>` albo cheatcode `load=`.

Trzy katalogi modułów na nośniku (nie mylić ich):

| Katalog | Co tam jest | Kiedy się ładuje |
|---|---|---|
| `/porteux/base/` | `000-kernel`, `001-core`, `002-gui`, `002-xtra`, `003-<pulpit>` — sam system z ISO | automatycznie; podmienia je tylko upgrade z nowego ISO |
| `/porteux/modules/` | moduły dodatkowe (Twoje + te z kreatora) | automatycznie przy każdym starcie |
| `/porteux/optional/` | moduły odstawione | tylko ręcznie (`activate`, `load=`) |

> **Locale spoza angielskiego:** baza PorteuX zawiera tylko locale `C`/`en_US`. Jeśli na ekranie lokalizacji wybierzesz np. `pl_PL.UTF-8`, instalator **automatycznie** pobierze moduł `08-multilanguage` (glibc-i18n) i umieści go w `/porteux/modules/`, żeby język działał już po pierwszym starcie — bez ręcznej aktywacji.

## Po instalacji

PorteuX nie ma menedżera pakietów w klasycznym sensie — dodatkowe oprogramowanie instaluje się przez **PorteuX App Store** (`porteux-app-store`, dostępny w menu pulpitu) albo ręcznie modułami `.xzm`.

- **Moduły z kreatora działają od razu** — leżą w `/porteux/modules/` i ładują się przy każdym starcie. Ręcznej aktywacji (`activate /porteux/optional/<moduł>.xzm`) wymagają tylko moduły, które sam wrzucisz do `/porteux/optional/`.
- **Dane logowania:** do momentu pierwszego uruchomienia (które stosuje Twoje ustawienia) obowiązują domyślne: `root`/`toor`, `guest`/`guest`. Skrypt first-boot ustawia Twoje hasła/użytkownika przy pierwszym starcie.
- **UMPC:** ewentualne uwagi poinstalacyjne zapisywane są do `/root/POST-INSTALL-NOTES.txt`.

## Aktualizacja systemu

PorteuX nie ma `apt`/`dnf`/`slackpkg` jako głównego mechanizmu — system to **moduły squashfs** (`.xzm`). Są **dwie** ścieżki aktualizacji, bo release publikuje jako osobne pliki tylko część modułów:

- **Moduły opcjonalne** (`05-devel`, `08-multilanguage`, `0050-multilib-lite`) — publikowane jako **datowane assety** (np. `08-multilanguage-current-**20260823**.xzm`). Podmiana po nowszym datowniku: tryb `--download`.
- **Baza** (`000-kernel`/`001-core`/`002-gui`/`002-xtra`/`003-<pulpit>` + kernel/initrd) — **NIE jest publikowana jako osobne assety**, siedzi tylko wewnątrz ISO i mieszka w `/porteux/base/`. Zmiana wersji systemu (np. **2.7 → 2.8**) = podmiana bazy z nowego ISO: tryb `--upgrade-base`.

Oba tryby robi ten sam helper z repo, korzystając z [github.com/porteux/porteux/releases](https://github.com/porteux/porteux/releases).

### Krok 0 — sprawdź, w jakiej sesji jesteś

Prawie każdy problem z aktualizacją sprowadza się do jednego: **czy bieżąca sesja ma zamontowaną Twoją warstwę `changes`**. Sprawdzenie zajmuje sekundę:

```bash
cat /proc/cmdline
```

- jest `changes=/porteux` (na FAT32 `changes=/porteux/changes.dat`) → wszystko OK, helper będzie w `PATH`,
- jest `changes=EXIT:/porteux` → tryb live: zmiany w RAM do czystego zamknięcia,
- **nie ma `changes=` w ogóle** → sesja bez Twojej warstwy: nie ma helpera, nie ma Twoich kont, root ma fabryczne `toor`. Patrz „Rozwiązywanie problemów" niżej.

### Gdzie jest helper

Instalator wgrywa `porteux-update-modules` sam, w fazie finalizacji, w **dwóch** miejscach:

| Ścieżka | Widoczna | Uwaga |
|---|---|---|
| `/usr/local/bin/porteux-update-modules` | tylko w sesji z zamontowaną warstwą `changes` | normalne wywołanie z `PATH` |
| `<nośnik>/porteux/porteux-update-modules` | **zawsze** — to zwykły plik na partycji | ratunek, gdy sesja nie ma warstwy: `bash /mnt/<dev>/porteux/porteux-update-modules --help` |

Obok drugiej kopii leży `porteux/UPDATE-README.txt` z tą samą ściągą. Instalacja zrobiona starszą wersją instalatora ma tylko pierwszą kopię — wtedy pobierz helper ręcznie:

```bash
curl -fsSL https://raw.githubusercontent.com/szoniu/porteux/main/scripts/porteux-update-modules.sh -o /usr/local/bin/porteux-update-modules
chmod +x /usr/local/bin/porteux-update-modules
```

> Uwaga: taki `curl` wykonany w sesji **bez** warstwy `changes` zapisuje plik do tmpfs i zniknie po restarcie.

### Aktualizacja modułów opcjonalnych

```bash
porteux-update-modules                 # tylko sprawdź — listuje co jest nieaktualne
porteux-update-modules --download      # ściągnij nowsze i usuń stare
reboot                                 # nowe moduły aktywują się przy starcie
```

Przykładowy wynik:

```
Updates available:
  MODULE                                INSTALLED  -> LATEST
  08-multilanguage                      20260228   -> 20260823
  05-devel                              20260228   -> 20260823
```

Helper (tryb opcjonalny):
- pyta GitHub API o ostatni release (z retry),
- skanuje **oba** katalogi: `/porteux/modules/` i `/porteux/optional/`, i podmienia moduł w miejscu (nie zmienia tego, czy ładuje się automatycznie),
- dopasowuje moduły po prefiksie nazwy (bez `-current-YYYYMMDD.xzm`),
- pobiera z `curl -C -` (wznowienie przerwanych transferów) i retry,
- usuwa starszą wersję dopiero po udanym pobraniu nowej,
- respektuje `MODULES_DIR=/inna/sciezka` (lub `--modules-dir`), jeśli trzymasz moduły gdzie indziej.

> Moduły są zawsze z **najnowszego** wydania. Na starszej bazie najpierw zrób `--upgrade-base`, potem `--download`.
>
> `--download` podbija **tylko moduły opcjonalne**. Bazy (`000`–`003`) tu nie zobaczysz — nie jest publikowana jako asset. Do zmiany wersji systemu służy `--upgrade-base` poniżej.

### Pełna aktualizacja wersji — np. 2.7 → 2.8 (`--upgrade-base`)

Baza żyje tylko w ISO, więc upgrade wersji pobiera nowe ISO i podmienia zawartość `/porteux/base` **in-place**, zachowując Twoje dane:

```bash
sudo porteux-update-modules --upgrade-base                 # pobierz ISO dla wykrytego wariantu
sudo porteux-update-modules --upgrade-base --iso /mnt/usb  # użyj już zamontowanego ISO/USB (bez pobierania ~1 GB)
```

Co robi:
- wykrywa Twój wariant pulpitu z modułu `003-<pulpit>` w `/porteux/base` i bierze pasujące ISO (kde/xfce/lxqt/…), sprawdza jego sumę, a po udanej podmianie kasuje plik,
- podmienia `000`–`003` + `vmlinuz`/`initrd` i mikrokod (+ `EFI/BOOT`), **zostawia `/porteux/changes` (Twoje dane), `/porteux/modules` i `/porteux/optional`**, zachowuje Twój `porteux.cfg` (czyli `DEFAULT`, `changes=`, `login=`),
- backup starej bazy i plików bootowych → `/porteux/.upgrade-backup-<data>`, w tym `rollback.sh`: `sudo bash /mnt/<dev>/porteux/.upgrade-backup-<data>/rollback.sh` przywraca poprzednią wersję, także po aktualizacji przerwanej w połowie.

> **Jądro istnieje w DWÓCH kopiach.** Instalacja trzyma `vmlinuz`/`initrd` zarówno na partycji danych, jak i na ESP — i to z ESP startuje komputer. Podmiana tylko jednej kopii = stare jądro przy nowej bazie, czyli brak pasujących `/lib/modules` i system, który nie wstaje. Helper sam znajduje ESP na tym samym dysku i aktualizuje obie kopie; gdy nie ma pewności, że zna wszystkie, **przerywa przed tknięciem czegokolwiek** i każe wskazać ją jawnie. PorteuX na innym dysku (np. pendrive, z którego startujesz) zostaje nietknięty:
>
> ```bash
> sudo porteux-update-modules --upgrade-base --esp /mnt/<esp>   # ESP zamontowany ręcznie
> sudo porteux-update-modules --upgrade-base --no-esp           # jądro jest tylko w jednym miejscu
> ```

**Z 2.x na 3.0:** wydanie 3.0 trzyma jądro w `boot/porteux` i startuje GRUB-em. Po aktualizacji instalacja zostaje przy swoim syslinuksie i `boot/syslinux`, tylko z nowym jądrem, więc menu i ustawienia się nie zmieniają. Helper założony razem z systemem tego jeszcze nie umie. Pobierz nowy i uruchamiaj jego, także w sposobie 2 niżej:

```bash
curl -fsSL https://raw.githubusercontent.com/szoniu/porteux/main/scripts/porteux-update-modules.sh -o /tmp/helper.sh
sudo bash /tmp/helper.sh --upgrade-base        # z innego medium: z --base-dir jak niżej
```

**⚠️ Najważniejsze — skąd to odpalić.** Nie nadpiszesz bazy, która jest właśnie w użyciu (moduły `.xzm` działającego systemu są loop-montowane). Helper sprawdza to przez `losetup` i **odmówi na żywym systemie**. Dwa bezpieczne sposoby — **żaden to nie reinstalacja**:

**1. Ten sam dysk, bez drugiego USB — `copy2ram` dopisany do TWOJEJ etykiety.**

Upstreamowe menu ma osobną pozycję „Copy To RAM", ale ona pochodzi z ISO i **nie zawiera `changes=`** — wejście w nią startuje system bez Twojej warstwy (stąd klasyczne „`porteux-update-modules`: nie ma takiego polecenia"). Instalator od tej wersji wpisuje `changes=` również do niej, ale na starszej instalacji zrób tak:

```
Esc                → pokaż menu (jest ukryte)
strzałki           → podświetl SWOJĄ domyślną pozycję (Graphics Mode)
Tab                → edycja linii startowej
dopisz na końcu:   copy2ram
Enter
```

Po starcie:

```bash
cat /proc/cmdline                          # musi mieć i changes=/porteux, i copy2ram
sudo porteux-update-modules --upgrade-base
```

**2. Z innego medium** — zbootuj z USB z nową wersją (albo dowolnego live z bashem i curlem), wskaż instalkę na dysku:

```bash
sudo bash /mnt/<dev>/porteux/porteux-update-modules --upgrade-base --base-dir /mnt/<dev>/porteux/base
```

Po sukcesie: `reboot`. Jeśli po dużym skoku (glibc/GCC/KDE/Qt) stary overlay `changes` rozjedzie się z nową bazą — użyj rollbacku z komunikatu helpera. (`--force` pomija bramkę live — tylko gdy wiesz, co robisz.)

### Rozwiązywanie problemów

**`porteux-update-modules: command not found` (albo: „nie ma takiego polecenia/pakietu")**

To nie brak pakietu — helper to zwykły skrypt, którego w tej sesji po prostu nie widać. Po kolei:

1. **Czy sesja ma Twoją warstwę?**
   ```bash
   cat /proc/cmdline
   ```
   Brak `changes=` → zbootowałeś etykietę bez persystencji (najczęściej gotową pozycję „Copy To RAM"). Zrestartuj i dopisz `copy2ram` do własnej etykiety przez `Esc` → `Tab` (procedura wyżej).

2. **Czy plik w ogóle jest na dysku?**
   ```bash
   ls -l /mnt/*/porteux/porteux-update-modules /mnt/*/porteux/changes/usr/local/bin/ 2>/dev/null
   ```
   Jest → uruchom po ścieżce bezwzględnej, bez `PATH`:
   ```bash
   sudo bash /mnt/<dev>/porteux/porteux-update-modules --upgrade-base
   ```

3. **Napraw etykiety bootowe raz na zawsze** (instalacja ze starszego instalatora — `changes=` tylko na etykiecie domyślnej):
   ```bash
   sudo porteux-update-modules --fix-persistence
   ```
   Dopisuje `changes=/porteux` (na FAT32 `changes=/porteux/changes.dat`) do każdej etykiety poza `fresh`/`text-fresh`, w każdej znalezionej kopii `porteux.cfg` i `grub.cfg` (partycja danych **i** ESP), z backupem `porteux.cfg.bak-<data>`; nigdy nie nadpisze configu wynikiem, w którym zabrakłoby etykiet. Gdy znajdzie więcej niż jedną instalację, wypisze listę i poprosi o `--yes` albo o wskazanie jednej: `--cfg /mnt/<dev>/boot/syslinux/porteux.cfg`. Opcjonalnie `LOGIN_USER=<user>` przywraca też autologin.

**Po boocie root ma hasło `toor`, nie ma mojego konta** — ten sam powód: sesja bez warstwy `changes`. Nie instaluj ponownie, tylko zbootuj etykietę z `changes=/porteux` (albo napraw ją `--fix-persistence`).

**`ERR: no 003-<desktop> base module ...`** — helper nie znalazł bazy. Wskaż ją wprost: `--base-dir /mnt/<dev>/porteux/base`.

### Dodatkowe oprogramowanie

Na pojedyncze aplikacje używaj **`porteux-app-store`** (z menu pulpitu) — to GUI do instalacji modułów z repozytorium społeczności. Helper powyżej obsługuje **moduły systemu** (opcjonalne przez `--download`, pełna baza/wersja przez `--upgrade-base`), App Store — resztę.

## Presety

Konfigurację można zapisać i ponownie użyć:

```bash
# Zapisz podczas instalacji (ekran 15)
# Wczytaj na innym komputerze: w kreatorze „Load from file"
./install.sh
```

Presety są przenośne między maszynami — wartości sprzętowe (GPU, dyski) są re-wykrywane przy imporcie. **Hashy haseł w presecie nie ma**, chyba że wybierzesz to przy zapisie (presety zapisane przed 31.12.2026 je mają, więc usuń z nich linie `ROOT_PASSWORD_HASH` i `USER_PASSWORD_HASH`, zanim komuś je dasz); bez nich kreator pyta o hasła po wczytaniu, a `--install` z takim plikiem przed podziałem dysku.

### Hashe haseł w systemach zainstalowanych do 31.12.2026

Starszy instalator zostawiał hashe haseł w `/etc/rc.d/rc.porteux-setup` (czyta go tylko root). Po pierwszym uruchomieniu ten plik nie jest już potrzebny:

```bash
sudo rm /etc/rc.d/rc.porteux-setup
```

## Wznawianie instalacji

Po przerwie w zasilaniu lub błędzie:

```bash
./install.sh --resume    # Skanuje dyski w poszukiwaniu checkpointów
```

Instalator zapamiętuje ukończone fazy i wznawia od ostatniej nieukończonej.

`--resume` **nigdy nie partycjonuje ani nie formatuje**: montuje znalezioną instalację albo kończy komunikatem. Nazwy partycji przelicza od miejsca, w którym znalazł dane, więc inna kolejność dysków po restarcie nie szkodzi. Wybór innego dysku w kreatorze to nowa instalacja na nim, a przerwana zostaje nietknięta.

## Zdalna instalacja przez SSH

Możesz uruchomić instalator zdalnie przez SSH — przydatne gdy maszyna docelowa nie ma monitora lub klawiatury.

### Na maszynie docelowej (bootowanej z Live ISO)

```bash
# 1. Ustaw hasło root
passwd root

# 2. Uruchom sshd
# PorteuX Live (Slackware — sysvinit):
chmod +x /etc/rc.d/rc.sshd
/etc/rc.d/rc.sshd start

# Jeśli bootujesz z innego Live ISO (np. Void):
# xbps-install -Sy openssh && ssh-keygen -A
# echo "PermitRootLogin yes" >> /etc/ssh/sshd_config
# ln -sf /etc/sv/sshd /var/service/sshd

# 3. Zezwól na logowanie root (jeśli zablokowane)
sed -i 's/^#PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
/etc/rc.d/rc.sshd restart

# 4. Sprawdź IP
ip -4 addr show | grep inet

# 5. Zweryfikuj
ss -tlnp | grep 22    # powinno: LISTEN
```

### Z innego komputera

```bash
ssh root@<IP-maszyny-docelowej>
git clone https://github.com/szoniu/porteux.git
cd porteux
./install.sh
```

### Ponowna instalacja z nośnika PorteuX

Nośnik PorteuX, który znajdzie na dysku zainstalowane PorteuX, uruchamia je zamiast siebie. Instalator nie nadpisze wtedy dysku, z którego sam działa: odmówi i niczego nie zmieni. Uruchom nośnik jeszcze raz z pozycji „Copy To RAM".

### Użyj tmux — ochrona przed zerwaniem SSH

**Ważne:** Jeśli połączenie SSH się zerwie, instalacja w zwykłej sesji zostanie przerwana. **Zawsze uruchamiaj installer w tmux:**

```bash
# Na maszynie docelowej (po połączeniu SSH):
# Jeśli tmux nie jest zainstalowany: installpkg tmux (Slackware) lub pobierz statyczną wersję
tmux new -s install

# Sklonuj i uruchom
git clone https://github.com/szoniu/porteux.git
cd porteux
./install.sh
```

Jeśli połączenie SSH się zerwie:
```bash
# Połącz się ponownie
ssh root@<IP>
tmux attach -t install
```

Instalacja nadal działa w tle — nic nie stracisz.

### Monitorowanie z drugiego połączenia

```bash
ssh root@<IP>

# Logi w czasie rzeczywistym
tail -f /tmp/porteux-installer.log
```

### Rozwiązywanie problemów z SSH

- **`Connection reset by peer`** — sshd nie działa. Sprawdź: `/etc/rc.d/rc.sshd status` (Slackware) lub `ss -tlnp | grep 22`.
- **`Permission denied (publickey)`** — dodaj `PermitRootLogin yes` do `/etc/ssh/sshd_config` i restartuj sshd.
- **`Permission denied, please try again`** — hasło nie ustawione. Uruchom `passwd root` na maszynie docelowej.
- **Brak tmux na Live ISO** — użyj `screen` jako alternatywę, lub pobierz statyczny tmux: `curl -LO https://github.com/tmux/tmux/releases/...`

## Menu naprawcze

Gdy komenda zawiedzie, instalator wyświetla menu:
- **Retry** — powtórz komendę
- **Shell** — otwórz shell do diagnostyki
- **Continue** — pomiń i kontynuuj
- **Log** — pokaż log
- **Abort** — przerwij instalację

## Backend TUI

Instalator obsługuje 3 backendy (priorytet: gum > dialog > whiptail):
- **gum** — dołączony w repo (`data/gum.tar.gz`), zero zależności
- **dialog** — jeśli zainstalowany w systemie Live
- **whiptail** — fallback

## Struktura projektu

```
install.sh          — Główny orkiestrator
configure.sh        — Wrapper: tylko konfiguracja
lib/                — Moduły biblioteczne (nigdy nie uruchamiaj bezpośrednio)
tui/                — Ekrany interaktywne (return 0=dalej, 1=wstecz, 2=przerwij)
data/               — Bazy danych, zasoby statyczne (gum, dialogrc, baza GPU, mirrory)
scripts/            — Narzędzia poinstalacyjne (porteux-update-modules)
presets/            — Przykładowe konfiguracje
hooks/              — Przykłady hooków (before_*/after_*)
tests/              — Testy (standalone bash)
docs/               — Notatki (TESTING-NOTES.md)
CLAUDE.md           — Kontekst techniczny dla Claude Code
```

## FAQ

**Jak długo trwa instalacja?**
~5-15 minut (zależnie od prędkości internetu do pobrania ISO ~500 MB-1 GB).

**Czy mogę zainstalować na VM?**
Tak, QEMU/KVM i VirtualBox są obsługiwane. W VM nie potrzebujesz Live USB — uruchom instalator bezpośrednio z terminala.

**Czym się różni od oficjalnego instalatora PorteuX?**
Oficjalny "instalator" to prosty skrypt kopiujący pliki na USB. Ten instalator zapewnia pełny wizard TUI z partycjonowaniem, dual-boot, detekcją sprzętu, persystencją i wiele więcej.

**Czy obsługuje Secure Boot?**
Nie w obecnej wersji. PorteuX oficjalnie nie wspiera Secure Boot. Wyłącz Secure Boot w BIOS/UEFI.

**Co to jest "Copy to RAM"?**
Tryb, w którym cała baza systemu jest kopiowana do RAM-u przy starcie. Po załadowaniu moduły `.xzm` na dysku nie są już trzymane otwarte — dlatego to jedyny sposób na `--upgrade-base` bez drugiego nośnika. Wymaga 4+ GB RAM. **`copy2ram` to nie jest tryb persystencji:** etykieta bootowa musi nieść również `changes=/porteux`, inaczej sesja wstanie bez Twojej warstwy (bez kont, bez helpera aktualizacji). Przy `changes=/porteux` nośnik pozostaje zamontowany, bo zapisy idą na dysk na bieżąco.
