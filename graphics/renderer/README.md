# Renderer del desktop corrente

Il sistema di sviluppo usa Native3D Wire2 con driver ufficiale v0.4. Renderer `2dee2e93f270` e server `135dd051bbc7` sono una coppia: non sostituire un solo binario. QEMU, backend, percorsi e hash della base qualificata sono nel [piano](../../docs/RESTART_PLAN.md).

Il runtime del clone è autonomo; sorgenti e ricette del renderer effettivamente in uso sono conservati privatamente in `Perpendicular Research/WGC-GPU-20261024/host-7`. Il nome storico della directory non indica uso di IVSHMEM. Il nuovo launcher riprende il solo percorso immagini GPU del worker già installato: frameChannel=true per metadati/ACK delle finestre, mentre il desktop conserva lo scanout nativo. Non sono cambiati i binari del renderer.

## Contratti e sorgenti conservati

Il guest ufficiale richiede renderer `cf5af71359b224a9a482e9b5a67f8160497dc951` e generatore `f510a6e41ea89a6d626de4da9d9b02978a770e37`, come vincolato nel [manifest guest](../../guest/graphics-driver.json). Le versioni guest e immagini host sono distinte; Wire2 da solo non certifica la compatibilità.

Le patch conservate descrivono componenti del percorso grafico e ricette per basi specifiche:

- `context-retirement.patch`, `context-admission.patch` e `context-admission-channel.patch`: ritiro dopo raccolta effettiva del figlio, ammissione prima di creare il worker e mantenimento delle immagini ancora in uso. Le varianti di ammissione appartengono a basi diverse.
- `import-lifetime.patch` e `import-marker.h`: marker legato alla vita della risorsa, senza trattenere indefinitamente gli import COM.
- `resource-retirement.patch`: ritiro individuale delle risorse con identità e conferme del controllo host corrispondente.
- `scanout-selection.patch`: ritiro delle copie pronte non selezionate, preservando lease e lavoro GPU incompleto.
- `wire2-update-context.patch`: contesto D3D11 del guest conservato in RESOURCE_UPDATE; richiede il peer Wire2 corretto.
- `initial-capture-decline.patch`: rifiuto iniziale della cattura multi_ring non supportata senza chiudere globalmente i contesti. Non implementa lo snapshot multi_ring.
- `shared-handle-diagnostics.patch`: diagnostica opzionale e limitata delle API già rifiutate, senza implementarne il supporto.
- `wgc-export.inc` e `wgc-export-timing.patch`: export host ancora compilato nel renderer attuale, conservato dopo la rimozione del prototipo delle finestre individuali.

Le ricevute private identificano quali input appartengono a ogni build. Non applicare indistintamente tutte le patch a un runtime e non aumentare limiti o indebolire identità/readiness per aggirare un guasto.

## Ricostruzione e verifica

`scripts/rebuild-neptune-ring.py` compila la candidata isolata per il
ripristino di una coda Neptune svuotata. Usa il build locale della coppia
renderer/server e verifica le sezioni ricostruite contro i binari distribuiti.
Il [pin](restore-drained-ring.json) fissa i sorgenti della patch e l'header
DXMT. La verifica esegue due worker successivi e controlla che il secondo
consumi il comando dal cursore recuperato usando il numero di sequenza
salvato. La candidata espone un'operazione host e richiede un blob ricreato
prima della ripresa. La distribuzione della VM principale usa la coppia
ordinaria. [Evidenze e limiti](../../docs/VERIFICATION.md#14-dicembre--ripristino-del-cursore-neptune-in-un-nuovo-worker)

Lo stesso builder verifica il [trasferimento di una texture D3D11](restore-d3d11-texture.patch).
Le operazioni host copiano il contenuto in un blob SHM e lo ripristinano
sotto l'identificativo Wire2 salvato. Il dispositivo deve già esistere nel
nuovo worker. Il trasferimento richiede un contesto senza ring registrati e
accetta texture default BGRA o RGBA semplici, a un solo subresource e senza
condivisione. La prova verifica i pixel e poi usa lo stesso identificativo
per un aggiornamento attraverso il ring ripreso.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--identità-e-contenuto-d3d11-nel-renderer-ripreso)

La [cattura dei ring](capture-neptune-rings.patch) aggiunge il parcheggio via
host, l'esportazione dei descrittori della coda e il recupero del cursore dei
canali di risposta. Il trasferimento D3D11 può avvenire mentre il ring resta
parcheggiato. L'host deve avere fermato i produttori guest e atteso il ritiro
dei fence. La prova verifica sia il nuovo processo sia la prosecuzione in
quello originale dopo un tentativo rifiutato.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--acquisizione-di-ring-risposte-e-texture-nello-stesso-checkpoint)

Il [checkpoint dei render target D3D11](checkpoint-d3d11-targets.patch)
ricava dal worker parcheggiato le identità Wire2, i riferimenti COM, i pixel
e le associazioni fra dispositivo, contesto immediato, texture e viste
di rendering. Un worker vuoto ricrea gli oggetti e verifica le viste
associate prima di pubblicarle alla coda ripresa. La prova copre
`OMGetRenderTargets` e un nuovo `ClearRenderTargetView` eseguito da quella
coda. La candidata rifiuta i tipi di oggetto estranei a questo formato
e i contesti differiti. Gli altri stati D3D11, le risorse condivise, lo
scanout e la serializzazione QEMU restano da integrare.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--ripresa-delle-viste-di-rendering-d3d11)

Il [checkpoint dei draw D3D11](checkpoint-d3d11-draw.patch) estende il formato
alla versione 2. Con `PERP_NEPTUNE_CHECKPOINT_D3D11=1` dall'avvio del renderer,
conserva il bytecode dei vertex e pixel shader senza class linkage, i relativi
binding, la topologia, i viewport e gli scissor del contesto immediato. Il
nuovo worker può eseguire un altro `Draw` senza ricreare gli shader dal guest.

Per ripetere la prova, compila `compile-checkpoint-shaders.c` con
`clang --target=x86_64-pc-windows-msvc -O2 -ffreestanding -fno-stack-protector -c`.
Collega l'oggetto con `lld -flavor link /machine:x64 /subsystem:console /entry:entry /nodefaultlib`
e le librerie di importazione x64 di `d3dcompiler_47.dll` e `kernel32.dll`.
Esegui il binario con Wine 11.0 in una directory privata che contenga
`checkpoint-draw.hlsl` e `checkpoint-tessellation.hlsl`. Passa la directory con i quattro file DXBC risultanti
a `rebuild-neptune-ring.py --shader-directory`. Il builder verifica i
digest pinned e passa al secondo worker solo il file di checkpoint.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--ripresa-di-un-draw-d3d11-con-shader-attivi)

Il [checkpoint delle texture esportate](checkpoint-d3d11-shared.patch)
estende il grafo D3D11 alla versione 3. Conserva una texture DXMT locale
creata con `D3D11_RESOURCE_MISC_SHARED`, preserva il suo layout e riallestisce
l'export con lo stesso blob ID prima che QEMU lo rivendichi. Il broker
ricostruisce le proprie identità e consegna nuove copie immutabili.
Il percorso accetta un solo export per texture.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--ripresa-dello-scanout-neptune-nel-publisher-nativo)

Il [checkpoint delle texture importate](checkpoint-d3d11-aliases.patch)
porta il grafo alla versione 4. Salva la risorsa VirtIO e il layout di
ogni texture importata. Il nuovo renderer ricrea prima i proprietari.
Dopo che QEMU ha inoltrato gli attach, apre nella texture importata lo
stesso backing del proprietario, anche con dipendenze in entrambe le
direzioni. Texture con layout e sincronizzazione diversi dal caso DXMT
lineare qualificato restano fuori dal formato.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--ripresa-di-texture-condivise-tra-due-worker)

`prepare-native-wire2.py` prepara sorgenti da archivi, generatore e inventari pinned. `package-native-wire2.py` confeziona soltanto gli output della coppia originariamente qualificata; non è il confezionatore universale di host-7. I vecchi adattatori `rebuild-native-renderer.py` e `rebuild-local-graphics.py` richiedono le proprie basi e non aggiornano automaticamente il runtime Wire2 corrente.

`scripts/rebuild-native-export.py` conserva la ricetta dell’export host e richiede `.build/Native3D` e un riferimento coerente. La presenza dello script non dimostra che gli input di ogni ricetta storica siano ancora disponibili o che una ricostruzione identica sia stata verificata dopo la pulizia. Per cambiare il renderer partire dagli input privati host-7, produrre una nuova coppia, registrare provenienza e qualificare il passaggio interessato nell’app reale.

I controlli C accanto alle patch verificano confini circoscritti del broker; non qualificano il driver, tutte le app Windows o la durata della VM. Saturazione delle risorse, recupero e guasti WGC restano nel [registro](../../docs/KNOWN_ISSUES.md). Le candidate fence/DWM e IVSHMEM restano ritirati; non riattivarli per il normale resize o per la libreria. Il percorso finestre ripreso è in NativeWindowFrames e guest/src/windows/gpu.rs; non è il ripristino dell’intero prototipo storico.

Il difetto Wait/Signal del driver ufficiale v0.4, [segnalato upstream](https://github.com/osy/kvm-guest-drivers-windows/issues/8#issuecomment-6374085762), resta aperto in GFX-007/TODO-016. Ritirati sono i tentativi di correzione; né il loro ritiro né un gate di pubblicazione circoscritto dimostrano corretto ordinamento di tutto il lavoro GPU.

Le ricette dei vecchi build, le prove Wire1 e gli esperimenti fence sono stati tolti da questa guida. Restano nel [diario](../../docs/VERIFICATION.md) e nella [versione storica](https://github.com/FedericoDeBona/perpendicular_desktop/blob/3589194/graphics/renderer/README.md), con i fallimenti e i limiti originali.
