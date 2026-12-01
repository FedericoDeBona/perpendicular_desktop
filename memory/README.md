# RAM dinamica su macOS ARM64

Stato: opt-in, ciclo reale protetto verificato nella nuova Windows IoT ARM64
LTSC pulita e controller automatico verificato anche nel desktop Native3D.
La IoT è ora la VM principale di Perpendicular0.2.2, installata in Applicazioni.
Stato prodotto: SYS-003 in
[KNOWN_ISSUES](../docs/KNOWN_ISSUES.md).

**Configurazione SMB,28 ottobre:** la condivisione delle cartelle usa la rete
privata della VM e non richiede più backing RAM condiviso. La migrazione della
93be6687 mantiene i4GiB fissi esistenti; la selezione cartelle non disabilita più
la politica automatica. La precedente qualifica dinamica rimane storica: nessun
nuovo ciclo RAM è implicato dalla migrazione filesystem. [Stato e verifiche](../docs/VERIFICATION.md#28-ottobre--migrazione-da-virtiofs-a-smbsamba).

I due script applicano modifiche circoscritte a un sorgente QEMU 10.0.12 UTM
privato, esterno al repository. Rifiutano sorgenti con anchor differenti:

```sh
python3 scripts/patch-qemu-memory.py /percorso/privato/qemu
python3 scripts/patch-qemu-virtio-mem.py /percorso/privato/qemu
python3 scripts/patch-qemu-memory-quiesce.py /percorso/privato/qemu
```

Il primo mantiene l'ownership delle sottopagine balloon da 4 KiB tra richieste,
per rilasciare una pagina host da 16 KiB soltanto quando tutte le sue sottopagine
sono nel balloon. Una bottom half ferma le vCPU, toglie temporaneamente la
mappatura HVF, applica `MADV_FREE_REUSABLE` e ripristina la mappatura. Il deflate
revoca il suggerimento prima di restituire anche una sola sottopagina. Reset e
cambi di topologia invalidano il tracking. Non cambia il discard generico.

Il secondo abilita virtio-mem su Darwin/HVF: mantiene il protocollo e il bitmap
upstream e sostituisce esclusivamente il backing anonimo privato che il guest
ha ceduto. Durante la sostituzione le vCPU sono ferme e la mappatura HVF assente;
indirizzo host e RAMBlock restano stabili. Shared/file-backed RAM e memslot
dinamici non sono supportati. Il ritorno in uso trova pagine azzerate. Nessuna
pagina ancora posseduta da Windows viene rimossa in base al solo target.

Flag runtime: `PERP_HVF_BALLOON_RECLAIM=1`, `PERP_HVF_VIRTIO_MEM=1`.
Virtio-mem richiede `dynamic-memslots=off`, `memory-backend-ram`, blocchi allineati
(nella prova 2 MiB), memoria massima sufficiente. Il build deve includere GICv3
(questa base lo include abilitando TCG; l'acceleratore selezionato resta HVF).
Le altre patch desktop del runtime qualificato vanno conservate separatamente.
La nuova gestione backing non supporta migrazione/checkpoint dello stato vivo:
un blocker esplicito impedisce di serializzare ownership non migrabile.

Entrambi i device espongono `perp-reclaim-stats` via QOM per distinguere target,
memoria realmente ceduta e fallimenti host. Il contatore di rilascio non basta:
servono footprint Mac, memoria utilizzabile Windows, integrità dei dati e ritorno
al bisogno. Le prove e i tentativi falliti sono nel
[diario](../docs/VERIFICATION.md#25-ottobre--ripresa-ram-e-preparazione-iot-pulita).

Driver balloon e virtio-mem devono essere ARM64 e accettati da Code Integrity
con Secure Boot attivo e TESTSIGNING disattivato. I binari scaricati e i dischi
non fanno parte di questo repository.


Il comando guest `memory_status` usa GlobalMemoryStatusEx. Il controller Mac
interroga guest e device ogni 3 secondi. Aggiunge memoria secondo l'uso Windows
e una riserva, entro il massimo configurato. Con il desktop in primo piano usa
una riserva doppia e la RAM iniziale come minimo. Riduce gradualmente di 128–512
MiB anche in primo piano, prima con hot-unplug fisico e poi con il balloon
quando blocchi occupati impediscono la rimozione. La disponibilità bassa
ferma la riduzione per 60 secondi e permette comunque di aggiungere RAM.
Durante una discordanza transitoria fra guest e device, il controller attende
senza modificare le richieste in corso. Lo snapshot atomico RAM/base/balloon
evita conteggi falsi durante l'unplug.

**Impostazioni → Sistema** mostra la RAM effettivamente assegnata al guest al
netto del balloon, i MiB che macOS può recuperare ora tramite balloon e il
totale dei MiB restituiti con hot-unplug dall'avvio della VM. Il pannello usa
le letture periodiche esistenti. La capacità massima si trova fra le impostazioni
modificabili a VM spenta.

La configurazione opzionale in machine.json è, ad esempio:

```json
{"memoryMiB":2048,"dynamicMemory":{"hotplugMiB":2048,"backgroundMiB":1536,"reserveMiB":512}}
```

Sono campi da aggiungere alla configurazione completa privata; token e dischi
non vanno copiati in Git. Il valore background è un minimo richiesto, non una
promessa di footprint: Windows può trattenere blocchi pinned e il processo ha
anche memoria del renderer/dispositivi. `pending` resta vero se la rimozione
fisica non raggiunge il target. Per soddisfare un aumento di domanda, il
controller restituisce prima la RAM del balloon fino al target e poi richiede
la RAM aggiuntiva necessaria. Servono app e controller
in esecuzione per la politica automatica; chiudere la sola finestra desktop
mantiene entrambi attivi.

I pin dei due pacchetti realmente provati sono in guest/memory-drivers.json.
Preparare una cartella con Balloon/balloon.{inf,sys,cat} e
VioMem/viomem.{inf,sys,cat}, poi passare `--memory-driver-dir` e la corretta
`--machine-directory` a scripts/bootstrap-guest.py. `--dry-run` verifica i pin
senza creare né collegare media. setup-machine.ps1 include install-memory.ps1:
cataloghi Microsoft Valid richiesti, normale elevazione Windows, nessuna
modifica a Secure Boot o TESTSIGNING. Non installa l'intero set di Tools UTM.

scripts/package-memory-runtime.py confeziona un QEMU già compilato e tutte
le sue dipendenze Mach-O in un nuovo pacchetto privato; --native aggiorna solo
l'eseguibile QEMU e il suo hash nel manifest grafico, conservando renderer,
server e backend. Il campo hvf_dynamic_memory_version=1 permette al frontend
di rifiutare un vecchio runtime nativo incompatibile. Il flag non sostituisce
la verifica reale. Il pacchetto può selezionare la VM tramite la chiave privata
Info.plist PerpendicularMachineDirectory o l'override di ambiente omonimo
PERPENDICULAR_MACHINE_DIRECTORY; il default ordinario è ora la cartella IoT.
Le build normali riutilizzano il runtime principale tramite copy-main-runtime.py,
anziché ricostruirlo con il preparatore upstream.

Le patch native aggiuntive conservano i tre handler HVF e il monitor della
base64a5e90 (native-desktop.patch), espongono EGL headless tramite ANGLE Darwin
(native-egl-headless.patch), e consentono una finestra PCI alta1 GiB in un
runtime HVF con entrambi gli opt-in RAM (native-memory-map.patch). Quest'ultima
rinuncia al minimo legacy256 GiB solo quando la finestra è esplicitamente più
piccola del default512 GiB. Il frontend la richiede per RAM dinamica+Native3D;
serve per il BAR GPU512 MiB, che non entra nella finestra bassa allineata, quando
l'apertura alta legacy eccede il PA range. La topologia normale resta invariata.
Il fetch istruzione consulta RamDiscardManager per i soli4 byte popolati;
non legge RAM hotremoved. Applicare queste patch dopo gli overlay scanout,
protocollo e input della base nativa corrispondente, non su QEMU upstream puro.
Nessuna patch consumer-demand o modifica WGC fa parte del percorso RAM.

Quando il sorgente include anche il backend Darwin di Perpendicular che registra
DISPLAY_TYPE_EGL_HEADLESS, applicare dopo la patch EGL
`native-display-registration.patch`: la versione stock non deve essere collegata
insieme a quella nativa. QEMU conserva l'ultima registrazione senza segnalare il
doppione; la sola build riuscita non conferma quindi il desktop. Verificare
perp-headless-stats.initialized, frame nativi consegnati/ACK e il desktop visibile.
Il medesimo profilo richiede `native-scanout-required.patch`: un errore di link
nel controllo di virgl_renderer_create_handle_for_scanout deve fermare la
configurazione. Correggere i percorsi delle librerie e azzerare la cache Meson,
senza interpretare un risultato negativo memorizzato come assenza della funzione.

**4 novembre, ottimizzazione del controller0.2.63, inclusa nella0.2.64 consegnata alla main:** il timeout20s
per il fallback balloon misura il progresso fisico dell'unplug, non i cambi
del target richiesto. Ridurre ancora una richiesta mentre i blocchi rimangono
pinned non riavvia l'attesa. Un vero cambiamento dei blocchi o un nuovo ciclo
la riavvia; il limite128MiB/poll e le riserve/emergenze restano conservati.
Una crescita parziale in background restituisce il target necessario, evitando
di sgonfiare tutto il balloon per poi restringerlo di nuovo. Primo piano ed
emergenza restituiscono sempre la capacità completa. Il controllo mirato è
`tests/MemoryUnplugProgressChecks.swift`; qualifica reale/main nel
[diario](../docs/VERIFICATION.md#4-novembre--primo-ciclo-ram-corrente-e-ritardo-del-fallback-balloon).

**Minimo condiviso dopo il blocco4 novembre (SYS-001).**
Le BH balloon e virtio-mem richiedono lo stop delle vCPU e ricontrollano gli
ACK con timer realtime2ms, lasciando il mainloop libero di completare resetGPU.
Nessun descrittore viene consumato o mapping toccato prima di tutti gli ACK.
Reset/unrealize cancellano timer e richiesta di pausa; ogni callback ricontrolla
gli ACK anche se un'altra callback RAM ha nel frattempo ripreso le vCPU.
La sola capacitàRAMv1 non basta: il runtime deve avere
`hvf_memory_quiesce_version=1`, ricette conformi a `memory/requirements.json`
e proprietà live `perp-quiesce-stats` su entrambi i device. Il controller.64
verifica le proprietà una volta perPID prima di cambiare target.

Per aggiornare un cache localev1 già qualificato, leggere source/build/pin dal
receipt memory-runtime del bundle locale, poi usare:

```sh
python3 scripts/rebuild-memory-quiesce.py \
  --source /cache/locale/qemu --build /cache/locale/qemu-build \
  --reference-app /Applications/Perpendicular.app \
  --output /nuova/cartella/privata --ninja /toolchain/locale/bin/ninja
python3 scripts/package-memory-runtime.py --native \
  --app /nuovo/bundle/privato.app \
  --qemu /nuova/cartella/privata/qemu-system-aarch64-unsigned \
  --quiesce-receipt /nuova/cartella/privata/receipt.json \
  --library-dir /Applications/Perpendicular.app/Contents/Resources/Native3D/lib \
  --library-dir /Applications/Perpendicular.app/Contents/Frameworks/Runtime/lib
python3 scripts/check-memory-runtime.py --app /nuovo/bundle/privato.app
```

Il builder convalida il pinunsigned e i due header del cache qualificato,
compila con2job e ripristina byte sorgenti/binario originali anche se fallisce;
non avvia VM. Output e backup restano privati. La ricettaM1/pin è in
`memory/releases/0.1.0-darwin-arm64-m1.json`; un altroMac deve ricostruire dal
proprio profilo compatibile. Il gate build/copy rifiuta runtimevecchi o metadati
non coerenti, senza trasferire automaticamente l'intero runtimeM1. Qualifica
Windows/ciclo/arresto richiesta separatamente nel diario; build sola non basta.

**ConsegnaM1.64:** QA protetta con integrità/ripristino e un arrestoACPI sotto
balloon attivo PASS; main runtime effettivo/driverfirmati allineati, background
3GiB→primo piano4GiB verificato. Unplug fisico parziale e hintreusable restano
distinti da RAMlogica, footprintHVF e memoria fisica unica. Le altre cause
SYS-001 e i costiCPU/GPU/disco non sono chiusi da questa prova.

Il riferimento del rebuilder deve corrispondere al cache v1: dopo aver salvato
la candidata il builder ripristina il vecchio unsigned nel cache. Per ripetere
il build usare il bundle v1 conservato prima dell'aggiornamento (sul M1,
base unsigned40bee491...), con il suo pin verificato. Il bundle aggiornato
resta il riferimento per le normali buildMac, che riusano il runtime corretto.
Un pin non corrispondente deve fermare il rebuilder.


### Cache con overlay monitor successivo alla ricevuta RAM

Il vecchio `memory-runtime.json` può descrivere l'unsigned prima dell'overlay
`app-monitor-mode.patch`, mentre `runtime.json` identifica il QEMU effettivo.
In quel caso non ricostruire o forzare il vecchio pin. Usare la ricevuta di link
che identifica il QEMU **attualmente installato**, con tutti gli oggetti locali:

```sh
python3 scripts/rebuild-memory-quiesce-local.py \
  --source /cache/locale/source --build /cache/locale/build \
  --link-receipt /ricevuta/locale/monitor/receipt.json \
  --reference-app /Applications/Perpendicular.app \
  --ninja /toolchain/locale/ninja --output /nuova/cartella/privata
```

L'adattatore rifiuta una ricevuta appartenente a un QEMU diverso. Ricostruisce
prima la base e richiede identità di **tutte** le sezioni codice/dati e delle
dipendenze con la canonica firmata, controlla i quattro sorgenti RAM condivisi
e i due helper di ownership. Applica la patch esistente soltanto a una copia,
ricompila tutti gli utilizzatori degli header individuati dalle dipendenze
Ninja (sul M4 quattro unità, incluse le due classi PCI), conserva e ricontrolla
l'inventario degli input di link. Non cambia sorgenti, oggetti o binari del
cache e non richiede di rigenerare Meson. Il pacchetto usa poi la stessa ricetta
`package-memory-runtime.py --quiesce-receipt .../receipt.json` e lo stesso gate.
La firma/UUID del relink possono differire: non si accetta una differenza nelle
sezioni eseguibili o nei dati. Qualifica runtime/Windows e distribuzione restano
passaggi distinti. La ricevuta RAM storica non prova l'assenza dei materiali del
QEMU successivamente distribuito.

**6 novembre, controller 0.2.83:** dopo la chiusura delle finestre, il passo di
rilascio usa il surplus misurato oltre due riserve: rimane 128 MiB vicino alla
pressione e cresce fino a 512 MiB quando Windows ha ampia memoria disponibile.
Con riserva 512 MiB, il massimo si applica da 1536 MiB disponibili. Target finale,
minimo/massimo, emergenza, attesa ACK e ripristino completo in primo piano non
cambiano. Il budget non è un ACK: blocchi pinned e avanzamento Windows possono
limitare il rilascio fisico. Verifiche mirate delle soglie e prova reale con hash
64 MiB, nuova allocazione e ritorno automatico a 8 GiB sono nel diario del
6 novembre; non è una riduzione qualificata del footprint fisico unico o del
minimo stabile. `releaseBudgetMiB` rende osservabile la decisione del controller.
