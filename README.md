# Minos — moderacja postów dla Discourse

Wtyczka do samodzielnie hostowanego Discourse, która wstrzymuje nowe posty, wysyła je do
oceny bramie Wergiliusz i stosuje werdykt, który brama odsyła podpisanym webhookiem:
publikuje post, publikuje go z zamaskowanymi fragmentami, odrzuca go albo zostawia
moderatorom — zgodnie z ustawieniami administratora forum. Jest częścią projektu Minos;
licencja GPL-2.0 (plik `LICENSE`).

> **Stan:** trasa B2B bramy jest otwarta produkcyjnie od 25 października 2026 r. Klucz i
> sekret webhooka wydaje operator bramy. Bez klucza wtyczkę można wypróbować z bramą
> testową (atrapą) z repozytorium `minos-moderation/client-php` — patrz
> `docs/development.md`.

## Jak to działa

1. Użytkownik publikuje nowy temat albo odpowiedź. Wtyczka zatrzymuje post w **kolejce
   przeglądu** Discourse (jako „Czeka na ocenę Minos — moderacja postów”), a autor widzi
   zwykły komunikat, że jego post czeka na zatwierdzenie.
2. W tle wtyczka wysyła tekst posta do bramy (`POST /api/v1/b2b/oceny`). Brama od razu
   potwierdza przyjęcie.
3. Werdykt przychodzi później — zwykle po kilku sekundach, najpóźniej po około 15
   minutach — jako podpisane żądanie na adres webhooka forum:
   `https://ADRES-TWOJEGO-FORUM/minos/webhook`. Wtyczka sprawdza podpis, zanim cokolwiek
   odczyta; dostawa z błędnym albo starym podpisem jest odrzucana.
4. Wtyczka stosuje werdykt:

   | Werdykt | Co się dzieje |
   |---|---|
   | `bezpieczne` | post zostaje opublikowany |
   | `ocenzurowane` | post zostaje opublikowany z fragmentami zamaskowanymi znakiem `█` albo czeka na moderatora — ustawienie `minos_censored_action` |
   | `zablokowane` | post czeka na moderatora albo zostaje odrzucony — ustawienie `minos_blocked_action` |
   | `nieocenione` | brama nie oceniła posta: decyduje ustawienie `minos_failure_mode` |
   | brak werdyktu w czasie `minos_timeout_minutes` | jak `nieocenione` |

5. Każda decyzja zostawia **notatkę dla moderatorów** w zgłoszeniu w kolejce przeglądu:
   werdykt, kategorie (np. `wulgaryzmy`, `nekanie`), powód i to, co wtyczka zrobiła. Gdy
   post z werdyktem `ocenzurowane` zostaje moderatorom (ustawienie, post dłuższy niż 3000
   znaków, maskowania nie da się nanieść, zapis się nie udał), druga notatka pokazuje
   tekst wysłany do oceny z fragmentami zamaskowanymi przez bramę (`█`), żeby moderator
   widział, co brama chciała ukryć — chyba że post zmieniono w kolejce po wysłaniu albo
   ktoś już się nim zajął: maska dotyczy wtedy starego tekstu, więc jej nie pokazujemy. Notatki zapisuje użytkownik systemowy jako notatki
   zgłoszenia (`ReviewableNote`), które ma bieżący Discourse; na wersji bez nich wtyczka
   działa tak samo, ale notatek nie ma — o decyzji świadczy wtedy tylko stan zgłoszenia
   (opublikowane, odrzucone, czeka). Notatka dłuższa niż 2000 znaków jest skracana, a
   notatka, której nie udało się zapisać, zostawia tylko wpis w logu.

Kilka zasad, które zawsze obowiązują:

- **Wtyczka nigdy nie zgaduje werdyktu.** Wartość, której nie zna, traktuje jak
  `nieocenione`.
- **Sygnał wsparcia.** Gdy brama uzna, że treść może świadczyć o kryzysie autora
  (samookaleczenie, sygnał `wsparcie`), moderatorzy dowiadują się o tym w swojej kolejce
  przeglądu, jaki by nie był werdykt: post wstrzymany czeka w niej z notatką, a post
  opublikowany (od razu albo wcześniej, w trybie `fail-open`) dostaje od użytkownika
  systemowego **flagę „powiadom moderatorów”** z wyjaśnieniem — nowe zgłoszenie w tej
  samej kolejce (Discourse wysyła wtedy wiadomość do grupy moderatorów). Taki post nigdy
  nie jest odrzucany, usuwany ani ukrywany automatycznie, a wtyczka nie wysyła w tej
  sprawie żadnej wiadomości autorowi. O tym decyduje człowiek. Sygnał przychodzi także
  wtedy, gdy moderator zdecydował o poście, zanim przyszedł werdykt (zatwierdził go,
  odrzucił albo zmienił jego treść): post zostaje taki, jakim go zostawił, a notatka w
  zgłoszeniu — i flaga, jeśli post jest opublikowany — mówi, że werdykt przyszedł **po
  decyzji moderatora**. Ponowna dostawa tego samego werdyktu nie dodaje drugiej flagi.
  Post odrzucony, usunięty albo ukryty nie może dostać flagi (Discourse na to nie
  pozwala), więc sygnałem jest wtedy sama notatka w historii jego zgłoszenia.
- **Reguły forum mają pierwszeństwo.** Post, który Discourse i tak wstrzymałby sam (np.
  od nowego użytkownika, ze słowem z listy obserwowanych słów, w kategorii wymagającej
  zatwierdzenia), czeka na moderatora jak zawsze; werdykt Minos jest wtedy tylko
  podpowiedzią w notatce. Dotyczy to także `fail-open`: taki post nigdy nie jest
  publikowany bez oceny.
- **Zmiana w kolejce.** Jeśli moderator zmieni treść posta w kolejce, zanim przyjdzie
  werdykt, werdykt dotyczy już innego tekstu — post czeka na decyzję moderatora. Zmieniony
  tekst nie jest wysyłany do oceny ponownie.
- **Maskowanie tylko pewne.** Jeśli zamaskowanych fragmentów nie da się bezpiecznie
  nanieść na treść w Markdownie albo zapisana w kolejce treść nie jest dokładnie
  zamaskowana, post nie jest publikowany, tylko czeka na moderatora.
- **Tytuł nigdy nie jest zmieniany.** Jeśli brama zamaskuje fragment tytułu nowego
  tematu, wtyczka nie publikuje tematu z innym tytułem: post czeka na moderatora, a
  notatka pokazuje tekst z maskami. Gdy taki werdykt przyjdzie po publikacji w trybie
  `fail-open`, post zostaje ukryty (z sygnałem wsparcia — zostaje widoczny i dostaje
  flagę), a tytuł pozostaje bez zmian.
- Moderator może w każdej chwili sam zatwierdzić albo odrzucić post w kolejce; późniejszy
  werdykt zostanie wtedy pominięty — poza sygnałem wsparcia, który i tak trafi do
  moderatorów (zob. wyżej).

Nie są wstrzymywane: posty moderatorów i administratorów (ustawienie `minos_skip_staff`),
posty botów i systemu, **wiadomości prywatne** (Discourse nigdy ich nie kolejkuje, a
ich treść jest prywatna) oraz posty **poza zakresem** wybranym przez administratora
(ustawienia `minos_categories`, `minos_exempt_groups`, `minos_max_trust_level`). Post
poza zakresem **nie jest oceniany wcale**: wtyczka niczego o nim nie wysyła ani nie
zapisuje, a Discourse publikuje go albo wstrzymuje według własnych reguł (np. post
nowego użytkownika nadal czeka na zatwierdzenie, jeśli tak każe forum). Domyślnie zakres
obejmuje wszystkie posty. Jeśli zakresu nie da się ustalić (np. kategoria posta nie
istnieje albo żadna z wybranych kategorii już nie istnieje), post jest moderowany.
Wtyczka nie ocenia **edycji** już opublikowanych postów.

## Instalacja

Potrzebny jest Discourse w wersji bieżącej (gałąź `latest`/`tests-passed`, tak jak jest
testowana wtyczka) oraz forum dostępne publicznie przez **HTTPS we własnej domenie**:
brama doręcza werdykty tylko po `https`, tylko na adres publiczny i nie podąża za
przekierowaniami.

1. Dopisz wtyczkę do pliku `containers/app.yml` (zwykle `/var/discourse/containers/app.yml`),
   w sekcji `hooks` → `after_code`:

   ```yaml
   hooks:
     after_code:
       - exec:
           cd: $home/plugins
           cmd:
             - git clone https://github.com/discourse/docker_manager.git
             - git clone --branch v0.1.0 --depth 1 https://github.com/minos-moderation/plugin-discourse.git minos-moderation
   ```

   To instalacja z **wydania** (tagu `v0.1.0`): przebudowa kontenera nie zmienia wersji
   wtyczki. **Aktualizacja:** zmień tag w `app.yml` i uruchom `./launcher rebuild app`.
   Lista wydań: https://github.com/minos-moderation/plugin-discourse/releases.

   Forum zainstalowane wcześniej z gałęzi `main` (wiersz bez `--branch`) pobiera przy każdej
   przebudowie najnowszy, jeszcze niewydany stan. Ten opis dotyczy gałęzi `main`, która ma
   ponad wydanie `v0.1.0` zgłoszenia błędnych werdyktów i zgodę `minos_report_consent`,
   ponowne wysłanie po włączeniu wtyczki tego, co czekało, oraz komunikat o brakach konfiguracji
   na każdej stronie panelu. Zanim takie forum przejdzie na tag `v0.1.0`, wyłącz
   `minos_report_consent` i poczekaj, aż z pulpitu zniknie komunikat o wycofaniu: wydanie
   `v0.1.0` nie umie wycofać przekazanych tekstów.

   **Co sprawdzono:** wtyczka przechodzi testy na bieżącym Discourse (`latest`) w środowisku
   testowym Discourse i z bramą testową (atrapą); te testy nie obejmują
   produkcyjnej bramy ani produkcyjnego forum.

2. Przebuduj kontener:

   ```bash
   cd /var/discourse
   ./launcher rebuild app
   ```

3. Poproś operatora bramy o klucz B2B dla forum i podaj mu adres webhooka:
   `https://ADRES-TWOJEGO-FORUM/minos/webhook` (jeśli forum działa w podkatalogu, adres go
   zawiera — opis ustawienia `minos_enabled` pokazuje go dokładnie). Operator poda
   **klucz** (zaczyna się od `wgb2b_`) i jednorazowo **sekret webhooka**.
4. W panelu administratora: **Ustawienia → Wtyczki**, filtr `minos`. Wpisz klucz i sekret,
   wybierz profil i zachowanie, na końcu włącz `minos_enabled`.
5. Jeśli wtyczka jest włączona, a brakuje klucza, sekretu webhooka albo poprawnego adresu
   bramy, **na górze każdej strony panelu administratora** widać komunikat, czego brakuje, z
   odnośnikiem do ustawień; znika, gdy uzupełnisz ustawienie (po samym włączeniu wtyczki
   odśwież stronę). Do tego czasu nowe posty przechodzą w tryb awarii. Ten sam komunikat mówi
   o wycofaniu zgody, którego brama jeszcze nie potwierdziła.
6. Sprawdź **pulpit administratora**: jeśli czegoś brakuje albo brama odrzuca konfigurację
   (np. zły klucz, profil spoza listy klucza), zobaczysz tam komunikat z kodem błędu. Tam
   też pojawia się informacja, do której godziny brama nie przyjmuje postów (wyczerpany
   dobowy limit klucza, przeciążenie).

## Ustawienia

| Ustawienie | Domyślnie | Znaczenie |
|---|---|---|
| `minos_enabled` | wyłączone | Włącza moderację nowych postów. |
| `minos_gateway_url` | `https://gateway.wergiliusz.app` | Adres bramy. Wymagany `https`; zwykłe `http` działa tylko z atrapą bramy na tym samym komputerze (`localhost`). |
| `minos_api_key` | puste | Klucz forum (nagłówek `X-Gateway-Key`). Pole tajne: nie trafia do logów ani na strony. Klucza, pod którym przekazano teksty postów do sprawdzenia przez człowieka, nie da się zmienić ani usunąć, dopóki brama nie potwierdzi ich wycofania albo nie odpowie, że nie zna tego klucza (zob. „Zgłoszenia błędnych werdyktów i zgoda”). |
| `minos_webhook_secret` | puste | Sekret, którym brama podpisuje dostawy. Bez niego żaden werdykt nie zostanie przyjęty, więc wtyczka niczego nie wysyła: nowe posty od razu przechodzą w tryb awarii. Pole tajne. |
| `minos_profile` | `forum_adult` | Profil oceny: `forum_adult` (forum dla dorosłych) albo `forum_teen` (forum dla dzieci i młodzieży). Musi być na liście profili klucza. |
| `minos_failure_mode` | `fail-closed` | Co zrobić z postem bez oceny: `fail-open` — opublikować, `fail-closed` — zostawić moderatorom. |
| `minos_timeout_minutes` | `20` | Po ilu minutach bez werdyktu post jest traktowany jak nieoceniony. Najmniej 20: brama próbuje doręczać werdykt do chwili krótko przed upływem 15 minut od przyjęcia posta (przy domyślnych ustawieniach bramy około 12 minut), a wtyczka zostawia margines. Mniejsza wartość zapisana we wcześniejszej wersji działa jak 20. |
| `minos_censored_action` | `publikuj_ocenzurowany` | Werdykt `ocenzurowane`: `publikuj_ocenzurowany` albo `zostaw_moderatorom`. |
| `minos_blocked_action` | `zostaw_moderatorom` | Werdykt `zablokowane`: `zostaw_moderatorom` albo `odrzuc`. |
| `minos_skip_staff` | włączone | Posty moderatorów i administratorów publikowane od razu, bez oceny. |
| `minos_categories` | puste (wszystkie) | Kategorie, w których nowe posty są wstrzymywane i oceniane — także w ich podkategoriach. Post z innej kategorii nie jest oceniany wcale. |
| `minos_exempt_groups` | puste (żadna) | Grupy, których członków wtyczka nie moderuje: ich posty nie są wstrzymywane ani oceniane. |
| `minos_max_trust_level` | `4` (wszyscy) | Najwyższy poziom zaufania autora, którego posty są wstrzymywane i oceniane; np. `1` — tylko nowi i podstawowi użytkownicy. Posty autorów z wyższym poziomem nie są oceniane wcale. |
| `minos_report_consent` | wyłączone | Zgoda forum na przekazanie tekstu posta do sprawdzenia przez człowieka razem ze zgłoszeniem błędnego werdyktu. Bez niej zgłoszenie zawiera tylko etykiety i numery. Włącza ją tylko administrator — aktualizacja nigdy. Wyłączenie wycofuje wszystkie przekazane teksty (zob. „Zgłoszenia błędnych werdyktów i zgoda”). |

## `fail-open` czy `fail-closed`

Brama może nie ocenić posta: odpowiedź `nieocenione`, brak werdyktu w czasie
`minos_timeout_minutes`, błąd konfiguracji (np. nieważny klucz) albo post bez własnego
tekstu do oceny. O tym, co wtedy, decyduje `minos_failure_mode`:

- **`fail-closed`** (domyślnie) — post czeka w kolejce przeglądu na moderatora, z notatką,
  dlaczego nie został oceniony. Nic nieocenionego nie trafia na forum samo, ale przy
  dłuższej awarii kolejka rośnie. Jeśli post czekał, bo werdykt nie przyszedł w czasie
  `minos_timeout_minutes`, a werdykt przyjdzie później, gdy nikt jeszcze nie zatwierdził
  ani nie odrzucił posta, wtyczka stosuje go tak, jakby przyszedł na czas (np.
  `bezpieczne` publikuje post). Gdy moderator zdążył już zdecydować, werdykt jest
  pomijany; gdy zmienił treść posta w kolejce, werdykt trafia tylko do notatki.
- **`fail-open`** — post zostaje opublikowany bez oceny (z notatką w historii zgłoszenia).
  Forum działa płynnie, ale w czasie awarii nic nie jest moderowane. Wyjątek: post, który
  Discourse wstrzymał sam, albo który moderator zmienił w kolejce, zawsze czeka na
  moderatora.

Jeśli werdykt dla posta opublikowanego w ten sposób jednak przyjdzie później, wtyczka go
stosuje: przy `zablokowane` post zostaje **ukryty** (moderator może go przywrócić), przy
`ocenzurowane` fragmenty zostają zamaskowane w opublikowanym poście (albo post zostaje
ukryty, jeśli tak każe `minos_censored_action`, maskowania nie da się nanieść albo maska
pada na tytuł tematu), a przy
`bezpieczne` nic się nie zmienia. Jeśli w międzyczasie ktoś już zajął się postem (edycja,
ukrycie, usunięcie, rozpatrzona flaga), jego decyzja zostaje. Post z sygnałem wsparcia
nigdy nie jest ukrywany: zostaje widoczny, a moderatorzy dostają notatkę i flagę w
kolejce przeglądu — także po takiej decyzji, z dopiskiem, że werdykt przyszedł po niej.

To samo ustawienie decyduje o postach dłuższych niż 3000 znaków: brama ocenia tylko ich
początek, więc przy `fail-closed` taki post (jeśli nie został zablokowany) czeka na
moderatora, a przy `fail-open` jest publikowany według werdyktu dla początku. Post, którego
początek wymagał maskowania (`ocenzurowane`), zawsze czeka na moderatora — w obu trybach.

Wtyczka uznaje post za przyjęty do oceny tylko po odpowiedzi bramy **202**. Chwilowe
przeciążenie bramy nie jest awarią: po odpowiedzi 429 (limit klucza, wspólny limit bramy,
pełna kolejka), 503 i każdej innej 5xx, po przekroczeniu czasu połączenia (także 408),
po błędzie sieci i po odpowiedzi 2xx innej niż 202 wtyczka ponawia wysyłkę po czasie,
który poda brama, a bez niego po 1, 2, 4… minutach (najwyżej po 15). Na ten sam czas
(najwyżej dobę) wstrzymuje wysyłkę **wszystkich** postów: kolejne posty czekają do końca
przerwy, nie wysyłając zapytań, więc pełna kolejka albo wyczerpany limit kosztuje jedno
odrzucone zapytanie, a nie jedno na post. Pierwsza przyjęta wysyłka kończy przerwę, a
zmiana klucza (`minos_api_key`) albo adresu bramy (`minos_gateway_url`) kończy ją od razu,
razem z komunikatem o limicie, także przy wyłączonej wtyczce.
Po przerwie wszystkie odłożone posty są wysyłane naraz. Gdy brama odmawia na dłużej, niż
post może czekać na werdykt (`minos_timeout_minutes`) — np. po wyczerpaniu dobowego
limitu klucza — post od razu przechodzi w tryb awarii, bez czekania i bez zapytania. Tak
samo przejściowe są trzy odpowiedzi 503 magazynu kluczy bramy (`klucz_odtwarzany`,
`magazyn_kluczy_nieuzgodniony`, `magazyn_niedostepny`): to nie znaczy, że klucz forum jest
błędny. Klucz zostaje w ustawieniach, wtyczka czeka tyle, ile poda brama, i wysyła ponownie
z tym samym kluczem, a w logach Discourse zapisuje kod i czas do ponowienia. Że odrzucony
jest sam klucz, mówi tylko odpowiedź 401. Każda inna odmowa bramy (inny kod 4xx, przekierowanie) to błąd
konfiguracji: post przechodzi w tryb awarii, a pulpit administratora pokazuje kod. Przy
wyczerpanym limicie dobowym i przy przeciążeniu bramy pulpit administratora pokazuje, do
której godziny (UTC) brama nie przyjmuje postów; komunikat znika o tej godzinie albo po
pierwszej przyjętej wysyłce.

Jeśli werdyktu, który przyszedł, nie da się zastosować (np. przez chwilowy błąd bazy),
wtyczka ponawia próbę co 5 minut, a po **24 godzinach** rezygnuje: post zostaje w stanie,
w jakim był (wstrzymany czeka na moderatora, opublikowany zostaje opublikowany), z
notatką „werdyktu nie udało się zastosować przez dobę”.

Wyłączenie wtyczki niczego nie publikuje ani nie usuwa: wstrzymane posty zostają w
kolejce przeglądu dla moderatorów. Po **ponownym włączeniu** posty, które czekały na ocenę i
o których nikt jeszcze nie zdecydował, są wysyłane do bramy od nowa, z nowym czasem na
werdykt (`minos_timeout_minutes`) — wtyczka nie publikuje ich ani nie oddaje moderatorom
tylko dlatego, że czas minął, gdy była wyłączona. Długa kolejka idzie po 30 postów na
minutę, a czas każdego posta liczy się od jego własnej wysyłki. Każda ponowna wysyłka liczy
się do limitu klucza i wspólnego limitu bramy, więc bardzo długa kolejka może sama któryś z
nich wyczerpać: jeśli brama odmówi wtedy na dłużej niż `minos_timeout_minutes`, dalsze posty
od razu przechodzą w tryb awarii (przy `fail-open` są publikowane bez oceny). Przy długiej
kolejce sprawdź to ustawienie, zanim włączysz wtyczkę.
Posty, które moderator w tym czasie zatwierdził albo odrzucił, zostają takie, jakimi je
zostawił. Werdykt, który przyszedł przed wyłączeniem, a nie został zastosowany, wtyczka
stosuje po włączeniu.

## Limit żądań Discourse a dostawy werdyktów

Discourse ogranicza liczbę żądań z jednego adresu IP: domyślnie 50 na 10 sekund i 200 na
minutę, w trybie `block`. Wszystkie dostawy werdyktów przychodzą z adresów bramy, więc
liczą się do tego limitu. Przy nagłym wysypie postów część dostaw dostanie odpowiedź 429;
brama ponawia je sama (po 5, 10, 20… sekundach, do chwili krótko przed upływem 15 minut
od przyjęcia posta, przy domyślnych ustawieniach bramy około 12 minut), więc zwykle nic
nie ginie — werdykt przychodzi tylko później. Na dużym forum, gdzie w ciągu 10 sekund może
powstać więcej niż kilkadziesiąt postów, podnieś limit w `containers/app.yml`, w sekcji
`env`, i przebuduj kontener:

```yaml
env:
  DISCOURSE_MAX_REQS_PER_IP_PER_10_SECONDS: 100
  DISCOURSE_MAX_REQS_PER_IP_PER_MINUTE: 400
```

Werdykt, który mimo ponowień nie dotrze w czasie `minos_timeout_minutes`, trafia do
ustawienia `minos_failure_mode`.

Wtyczka odpowiada bramie kodem 2xx tylko wtedy, gdy zapisała werdykt. Gdy forum jest w
trybie **tylko do odczytu** (np. podczas przywracania kopii zapasowej), Discourse odpowiada
na dostawę kodem 503, a brama ponawia ją przez około 12 minut od przyjęcia posta: werdykt
doręczony w tym czasie wraca po ponowieniu. Przerwa dłuższa niż około 12 minut gubi
werdykt — post czeka wtedy do końca czasu `minos_timeout_minutes` i przechodzi w tryb
awarii. Wyłączona wtyczka odpowiada na dostawy kodem 404.

## Raport: czas do werdyktu i werdykty

W panelu administratora, w **Raportach**, wtyczka dodaje raport „Minos — czas do werdyktu
i werdykty” (widoczny dla moderatorów i administratorów, gdy wtyczka jest włączona). Z
ostatnich 7 dni pokazuje: medianę (P50) i 95. percentyl (P95) czasu od przyjęcia posta
przez bramę (odpowiedź 202) do doręczenia werdyktu, liczbę postów, dla których ten czas
zmierzono, liczbę werdyktów `bezpieczne`, `ocenzurowane`, `zablokowane` i `nieocenione`
oraz liczbę postów, które zakończyły się bez werdyktu (tryb awarii po upływie czasu,
odmowie bramy albo błędzie konfiguracji). Liczby powstają z czasów i werdyktów, które
wtyczka i tak przechowuje przez 30 dni — raport nie zapisuje niczego nowego, nie wysyła
zapytań do bramy i nie zawiera treści postów, klucza ani sekretu.

## Zgłoszenia błędnych werdyktów i zgoda

Gdy **moderator** zdecyduje inaczej niż brama, wtyczka zgłasza bramie błędny werdykt —
po to, żeby usługa Minos mogła się poprawić:

- **przywrócenie posta, który brama zablokowała**: moderator zatwierdza w kolejce
  przeglądu post z werdyktem `zablokowane`, przywraca usunięty albo pokazuje ukryty;
- **ukrycie posta, który brama przepuściła**: moderator odrzuca w kolejce post z
  werdyktem `bezpieczne` albo `ocenzurowane`, usuwa opublikowany post, ukrywa go albo
  usuwa po zgłoszeniu (flagę „zgadzam się”, która zostawia post ukryty lub usunięty).

Wtyczka nie zgłasza decyzji, która zgadza się z werdyktem, decyzji o poście bez werdyktu
(nieocenionym, po upływie czasu, niewysłanym), działań samej wtyczki (tryb awarii,
spóźniony werdykt) ani usunięcia posta przez jego autora. Zgłoszenie dotyczy tylko osób z
uprawnieniami moderatora forum albo kategorii posta. Działa przy włączonej wtyczce
(`minos_enabled`); decyzja podjęta przy wyłączonej nie jest zgłaszana. Każda decyzja to
**jedno** zgłoszenie: ta sama decyzja odebrana dwiema drogami (np. flaga przyjęta z
usunięciem posta) jest zgłaszana raz, a odwrócenie decyzji to nowa decyzja i nowe
zgłoszenie. Wtyczka nie zgłasza ukrycia posta, którego brama oceniła tylko początek
(dłuższego niż 3000 znaków) — reszty brama nie widziała.

**Co idzie w zgłoszeniu**: identyfikator posta, którego wtyczka użyła przy ocenie
(`discourse:<numer zgłoszenia>.<numer próby>`), wersja werdyktu, etykieta bramy
(kwalifikacja i pierwsza kategoria), etykieta wynikająca z decyzji moderatora i profil
oceny. Nigdy dane autora ani moderatora.

**Tekst posta tylko za zgodą** (`minos_report_consent`, domyślnie wyłączona): przy włączonej
zgodzie zgłoszenie zawiera też tekst posta dokładnie taki, jaki brama oceniła (najwyżej
3000 znaków; może zawierać dane osobowe wpisane w treść), z polem `zgoda: true`. Brama
przekazuje go do sprawdzenia przez człowieka po stronie usługi Minos i sama go nie
przechowuje. Tekst idzie tylko wtedy, gdy zmienia się kwalifikacja, i tylko gdy forum ma
jeszcze dokładnie ten tekst, który oceniono (nie idzie np. dla posta zmienionego od tamtej
pory ani dla posta opublikowanego z maskowaniem). Zgoda jest sprawdzana jeszcze raz w
chwili wysyłki: zgłoszenie z kolejki wysłane po wyłączeniu zgody idzie bez tekstu. Przed
włączeniem zgody uzupełnij politykę prywatności forum.

**Wysyłka**: zgłoszenia czekają w bazie forum i co 5 minut wysyła je zadanie Discourse
(`Jobs::MinosReports`) — na forum z wieloma witrynami (multisite) osobno dla każdej z nich.
Odpowiedź `200` kończy zgłoszenie. Gdy recenzja nie przyjęła tekstu (`odrzucone`), pulpit
administratora mówi, że tekst przepadł; nie jest wysyłany ponownie. Przy `502`, `429`, `503`,
innym `5xx` albo braku odpowiedzi wtyczka wysyła **to samo** zgłoszenie ponownie — po czasie
z odpowiedzi bramy albo po minucie, dwóch, czterech… najwyżej co godzinę. Inna odpowiedź
`4xx` to błąd konfiguracji: wtyczka zapisuje jej kod w logu, pokazuje ją na pulpicie i nie
wysyła zgłoszenia ponownie. Przy wyłączonej wtyczce zgłoszenia czekają; po 30 dniach od
decyzji znikają, wysłane czy nie.

**Wycofanie zgody**: wyłączenie `minos_report_consent` (także przy wyłączonej wtyczce, także
zmiana wpisana wprost do bazy — wtedy przy najbliższym przebiegu zadania) usuwa tekst z
każdego czekającego zgłoszenia i kolejkuje wycofanie wszystkich przekazanych tekstów
(`wszystkie: true`) pod kluczem, pod którym je przekazano — a pod obecnym kluczem forum także
wtedy, gdy wtyczka nie pamięta żadnego przekazanego tekstu, bo baza przywrócona z kopii
zapasowej mogła ten zapis zgubić. Wtyczka wysyła je co 5 minut
także przy wyłączonej wtyczce i ponawia jak zgłoszenia, aż brama potwierdzi wycofanie
(`"wycofano": true`). Wycofanie czeka, aż skończy się wysyłka zgłoszenia z tekstem, która
właśnie trwa. Dopóki wycofanie czeka, pulpit administratora mówi o tym z ostatnim statusem
i kodem bramy, a gdy brama odmawia w sposób, którego ponawianie nie naprawi, albo nie
potwierdza wycofania przez godzinę, administratorzy dostają też wiadomość prywatną (i
e-mail, zgodnie z ich ustawieniami powiadomień) — najwyżej raz na dobę. Taka wiadomość
przychodzi od razu, gdy wycofania w ogóle nie da się wysłać: forum nie ma klucza albo ma już
inny, albo adres bramy jest nieprawidłowy. Gdy brama odpowiada, że nie zna klucza
(`401 brak_klucza`), wtyczka ponawia wycofanie co godzinę; jeśli brama odpowiada tak nadal po
**30 dniach od pierwszej** takiej odpowiedzi, wtyczka przestaje. Tyle samo czeka na klucz,
który zmieniono poza ustawieniami (np. wprost w bazie): po 30 dniach od zmiany przestaje. W
obu przypadkach mówi o tym w wiadomości i na pulpicie, a teksty zostają u recenzentów do
końca ich okresu przechowywania — o ich wycofanie trzeba poprosić operatora usługi Minos.

**Klucz**: tylko klucz, pod którym przekazano teksty, może je wycofać. Dlatego wtyczka nie
pozwala zmienić ani usunąć klucza (`minos_api_key`), dopóki pod obecnym kluczem są teksty
bez potwierdzonego wycofania. Klucz, pod którym nie przekazano żadnego tekstu (także
unieważniony), można zmienić zawsze.

**Przed unieważnieniem klucza albo usunięciem wtyczki** (Discourse nie uruchamia przy
usuwaniu wtyczki żadnego jej kodu, więc tę procedurę wykonuje administrator):

1. wyłącz `minos_report_consent` — nie wyłączaj wtyczki ani nie zmieniaj klucza;
2. poczekaj, aż z pulpitu administratora zniknie informacja „Minos — zgłoszenia błędnych
   werdyktów” o czekającym wycofaniu (przy działającej bramie najwyżej kilka minut; do
   tego czasu informacja podaje ostatni status i kod bramy);
3. dopiero potem unieważnij klucz albo usuń wtyczkę z `app.yml` i przebuduj kontener.

Jeśli zgoda jest już wyłączona, ale forum przywrócono wcześniej z kopii zapasowej (zapis o
przekazanych tekstach mógł zginąć), wyłącz najpierw wtyczkę (`minos_enabled` — wtedy żadne
zgłoszenie nie wyjdzie), włącz i od razu wyłącz `minos_report_consent`, a potem poczekaj jak
w kroku 2: wtyczka wyśle wycofanie wszystkiego pod obecnym kluczem.

Jeśli wycofania nie da się potwierdzić (brama stale odmawia albo klucz unieważniono
wcześniej), teksty przekazane pod tym kluczem zostają u recenzentów do końca ich okresu
przechowywania; poproś wtedy operatora usługi Minos o ich wycofanie. Usunięcie wtyczki nie
usuwa jej danych z bazy forum (`PluginStore`): czekające zgłoszenia (po kroku 1 już bez
tekstów) zostają tam do usunięcia przez administratora.

Wtyczka nie ma przycisku wycofania jednego zgłoszonego posta (`id`); zgodę cofa się w
całości.

## Co wtyczka wysyła, a czego nigdy

Do bramy trafia, dla każdego wstrzymanego posta:

- **identyfikator** `discourse:<numer zgłoszenia w kolejce>.<numer próby>` — bez żadnej
  treści; każda ponowna wysyłka ma własny numer. Werdykt dla wcześniejszej próby jest
  stosowany tylko wtedy, gdy ta próba wysłała ten sam tekst co ostatnia (i tylko raz na
  post); inaczej jest pomijany;
- **tekst** — taki, jaki widzi czytelnik: tytuł nowego tematu (jeśli to nowy temat),
  pusty wiersz i treść posta. Usuwane są znaczniki Markdownu i HTML (np. `**`, `*`,
  `[quote]`, `<b>`, komentarze `<!-- -->` razem z treścią), encje HTML zamieniane są na
  znaki (np. `&#117;` na `u`), a znaki niewidoczne (np. miękki dywiz) znikają — tak,
  żeby słowo rozdzielone znacznikiem dotarło do bramy w całości. Zostaje każde słowo,
  które czytelnik może zobaczyć — także w cytatach (razem z nazwą pokazaną w nagłówku
  cytatu), spoilerach, podsumowaniach sekcji zwijanych, tekstach alternatywnych i
  tytułach obrazków, żeby nie dało się niczego w nich ukryć. Kod (w blokach i między
  grawisami) idzie tak, jak jest zapisany, bo tak go widzi czytelnik. `[quote=…]`,
  którego Discourse nie pokazuje jako cytatu (np. w środku linii albo bez zamknięcia),
  idzie dosłownie; tak samo link wpisany wprost (`https://…`) i treść bloku HTML. Link
  albo obrazek BBCode z adresem (`[url=https://…]opis[/url]`, `[img]https://…[/img]`)
  stojący w linii obok innych słów też idzie dosłownie, razem z adresem.
  Podpowiedź, którą Discourse pokazuje po najechaniu kursorem (atrybut `title`), oraz
  adres, tytuł i etykieta linku zapisanego w Markdownie idą zaraz po słowie, w którym
  stoją, żeby go nie rozdzielić; innych atrybutów HTML (np. `href` w znaczniku `<a>`) wtyczka nie wysyła.
  Wysyłane jest **pierwsze 3000 znaków** (limit bramy). Post **bez własnego tekstu** —
  którego widoczna treść to tylko obrazek (także z tekstem alternatywnym albo tytułem),
  film, załącznik albo link bez widocznego opisu, ewentualnie ze znakami niewidocznymi
  (np. spacja zerowej szerokości, miękki dywiz) albo samą składnią Markdownu, która nie
  pokazuje czytelnikowi żadnego znaku (linia pozioma, pusty nagłówek, pusty blok kodu,
  pusta tabela) — nie jest wysyłany wcale,
  nawet z tytułem tematu: brama nie ocenia obrazów, a sam adres nie jest treścią. Taki
  post przechodzi w tryb awarii (`minos_failure_mode`), tak samo jak post, którego tekstu
  nie udało się odczytać z powodu błędu (w logu zostaje wtedy tylko nazwa klasy błędu).
  Adres wpisany wprost i widoczny dla czytelnika (`https://…`) jest tekstem i jest
  wysyłany; tak samo interpunkcja, którą czytelnik widzi (np. sama gwiazdka albo
  kreska — punktor pustej listy — czy kreski w nagłówku tabeli). Tekst alternatywny i
  tytuł obrazka idą tylko obok innych słów posta;
- **profil** z ustawienia `minos_profile`;
- **sygnały antyspamowe**: liczba linków w poście, to, czy to pierwszy post autora, oraz
  do 10 domen, do których prowadzą linki i obrazki (np. `example.com`, bez reszty adresu).

Po decyzji moderatora wbrew werdyktowi idzie też **zgłoszenie błędnego werdyktu**:
identyfikator, wersja werdyktu, dwie etykiety i profil, a tekst posta tylko za zgodą
forum (`minos_report_consent`); przy wyłączeniu zgody — jej **wycofanie**. Zob.
„Zgłoszenia błędnych werdyktów i zgoda”.

Wtyczka **nigdy** nie wysyła danych autora — adresu e-mail, adresu IP, identyfikatora ani
nazwy użytkownika — ani wiadomości prywatnych. Klucz trafia wyłącznie do nagłówka żądania do
bramy; ani klucz, ani sekret nie są zapisywane w logach ani pokazywane na stronach (wtyczka
pamięta tylko skrót SHA-256 klucza, pod którym przekazała teksty). W
logach Discourse wtyczka zapisuje ostrzeżenia z numerem zgłoszenia, statusem HTTP i kodem
błędu bramy, czasem do ponowienia, nazwą kroku, który się nie udał, i nazwą klasy błędu
(np. `ActiveRecord::RecordInvalid`) — nigdy treści komunikatu błędu, treści posta, ciała
żądania ani dostawy, klucza ani sekretu.

### Co wtyczka przechowuje i jak długo

Stan każdego wstrzymanego posta (czasy, próby, werdykt i skrót kryptograficzny treści)
wtyczka trzyma w bazie forum (`PluginStore`) i usuwa po **30 dniach**. Werdykt
`ocenzurowane` niesie wysłany tekst posta z fragmentami zamaskowanymi przez bramę: ten
tekst wtyczka trzyma tylko do zastosowania werdyktu, **najdłużej przez dobę**, a potem
usuwa go ze stanu posta. Oba terminy obowiązują także przy wyłączonym ustawieniu
`minos_enabled`: wyłączona wtyczka niczego nie wysyła ani nie stosuje, ale co 5 minut
nadal usuwa dane starsze niż te terminy. Oryginalnej treści posta wtyczka nie
przechowuje wcale.

Zgłoszenia błędnych werdyktów czekają w tej samej bazie do odpowiedzi bramy, najdłużej
**30 dni** od decyzji moderatora; ślad decyzji (etykieta, liczba zgłoszeń, czas — bez
danych moderatora) też 30 dni. Zgłoszenie złożone przy włączonej zgodzie niesie oceniony
tekst posta: wtyczka usuwa go po odpowiedzi bramy, przy wyłączeniu zgody i najpóźniej po
30 dniach. Wycofanie zgody wtyczka trzyma, dopóki brama go nie potwierdzi, i jeszcze 30
dni potem, razem ze skrótem SHA-256 klucza, którego dotyczy (nigdy samym kluczem).

Dłużej niż 30 dni zostają wpisy w **rejestrach samego Discourse**, które powstają, gdy
wtyczka działa — podlegają one zasadom przechowywania danych forum, a nie wtyczki, i
polityka prywatności forum powinna o nich mówić:

- **historia zgłoszenia w kolejce przeglądu**: oryginalna treść posta opublikowanego z
  maskowaniem prosto z kolejki (zmiana treści zgłoszenia) oraz notatki wtyczki — werdykt,
  kategorie, powód, sygnał wsparcia i, gdy post z werdyktem `ocenzurowane` został
  moderatorom, tekst z maskami bramy; widoczne dla moderatorów i administratorów;
- **historia edycji posta**: oryginalna treść posta zamaskowanego już po publikacji (gdy
  werdykt przyszedł po publikacji w trybie `fail-open`) — w **ukrytej** wersji, którą
  Discourse pokazuje tylko moderatorom i administratorom, także gdy forum udostępnia
  historię edycji wszystkim (`edit_history_visible_to_public`);
- **flaga „powiadom moderatorów”** przy sygnale wsparcia i wiadomość do grupy
  moderatorów, którą Discourse do niej dołącza (bez treści posta).

## Dla programistów

Budowa wtyczki, testy i praca z atrapą bramy: [`docs/development.md`](docs/development.md)
(po angielsku). Kontrakt bramy: `docs/contract.md` w repozytorium
`minos-moderation/client-php`.
