# Sospensione persistente della macchina virtuale

Il comando «Salva stato e chiudi» nella barra dei menu deve salvare su disco
lo stato della VM, terminare Perpendicular e i processi QEMU e riprendere la
stessa sessione con il 3D attivo alla successiva apertura. La X chiude solo la
finestra. Il menu mantiene anche lo spegnimento esplicito di Windows.
[TODO-025](../../docs/TODO.md#todo-025--ibernazione-e-ripresa-della-vm)

## Snapshot lato host

UTM 4.7.5 carica lo snapshot prima di riprendere le CPU ed esclude il
salvataggio con GPU `-gl` o NVMe emulato. Nel runtime M4 di Perpendicular,
`query-migrate` elenca anche il recupero delle pagine balloon HVF e la
sostituzione del backing virtio-mem HVF. Con snapshot interni, le variabili
EFI raw costituiscono un ulteriore impedimento perché il nodo è scrivibile.
[Implementazione UTM 4.7.5](https://github.com/utmapp/UTM/blob/v4.7.5/Services/UTMQemuVirtualMachine.swift#L236-L258)

La prova minima con RAM fissa, framebuffer software, disco VirtIO e EFI
qcow2 salva e ripristina la RAM in un nuovo processo QEMU. Conservare tutti
i nodi scrivibili, verificare gli errori del job `snapshot-save` prima
dell'uscita e avviare QEMU fermo con `-S` per il `snapshot-load` prima di
`cont`. La presenza del comando QMP e lo stato `concluded` del job da soli
non attestano il successo. L'app deve mantenere lo stato salvato in caso
di errore alla riapertura e lasciare disponibile la sessione corrente se
il salvataggio fallisce. Il profilo accelerato richiede un meccanismo per
conservare e ricostruire lo stato dei contesti e delle risorse host del
renderer, oltre al supporto degli altri dispositivi.
[Riferimento QMP](https://www.qemu.org/docs/master/interop/qemu-qmp-ref.html#command-snapshot-save)

## Candidata software per `virtio-ramfb`

Il QEMU 10.0.12 distribuito salvava la memoria di Windows PE ma al ripristino
lasciava inattivo il display. [La patch](virtio-ramfb-snapshot.patch) aggiunge
`virtio-ramfb/framebuffer` versione 1 e riusa lo stato `ramfb` esistente per
ricostruire la superficie dai dati ripristinati. Il builder richiede il file
QEMU fissato dal digest dei sorgenti, la ricevuta esatta della propria base e
il relink con sezioni identiche al riferimento. La verifica del binario
rifiuta una candidata priva della sottosezione VMState richiesta.

```sh
python3 scripts/rebuild-ramfb-snapshot.py \
  --source /private/qemu/source --build /private/qemu/build \
  --link-receipt /private/qemu/receipt.json \
  --reference-app /Applications/Perpendicular.app \
  --output /private/new-ramfb-candidate
```

Se il percorso dei vecchi header Epoxy è stato ritirato dalla macchina,
passare `--epoxy-include` con la directory che contiene `epoxy/gl.h`. L'output
è un eseguibile di prova firmato con riferimenti alle librerie del bundle usato
come base. Il ciclo locale con `virtio-ramfb`, RAM fissa, `virtio-blk-pci`, EFI
qcow2, swtpm e ISO di Windows 11 ARM64 ha ripreso e reso modificabile il testo
non salvato in Blocco note. Il save va eseguito dopo aver consegnato al guest
i rilasci dei tasti. La candidata resta fuori dalla build produttiva, che usa
il profilo accelerato. [Evidenze](../../docs/VERIFICATION.md#14-dicembre--snapshot-qemu-e-ripresa-della-vm)

## Checkpoint su file con NVMe

Per EFI raw, il percorso provato usa `stop`, `mode=cpr-reboot` e `migrate`
su un URI `file:`. Il processo di destinazione parte con `-S -incoming defer`,
applica la stessa modalità e carica il file con `migrate-incoming` prima
di `cont`. Il percorso presuppone che disco e firmware appartengano alla
stessa istanza del checkpoint. [Riferimento CPR](https://www.qemu.org/docs/master/devel/migration/CPR.html#cpr-reboot)

La [patch NVMe](nvme-checkpoint.patch) adatta la serie QEMU upstream alla base
10.0.12. Il controller svuota gli I/O e pubblica i completamenti prima che
QEMU copi la RAM. Lo stato contiene registri, code, cursori, richieste asincrone
e il namespace implicito. Nella candidata serve `--with-nvme` nel comando di
build riportato sopra e `x-perp-checkpoint=on` sul controller con `drive=`
in entrambe le istanze QEMU. La ricetta verifica i digest dei [sorgenti fissati](nvme-checkpoint.json),
la presenza dello stato versione 1 e la proprietà di attivazione. I controlli
upstream continuano a rifiutare configurazioni come CMB, PMR, SPDM e SR-IOV.
La sospensione del profilo accelerato richiede anche lo stato del renderer
e la memoria dinamica HVF.

## Checkpoint della memoria dinamica HVF

Per aggiungere la [patch memoria](hvf-memory-checkpoint.patch) alla candidata,
passare `--memory-quiesce-build` con la directory della build quiesce locale
usata dal runtime di riferimento. La ricetta controlla il link reale e i
[digest dei sorgenti](hvf-memory-checkpoint.json). In entrambe le istanze
impostare `PERP_HVF_MEMORY_CHECKPOINT=1` insieme alle opzioni HVF del profilo
dinamico e usare `mode=cpr-reboot` su file. Negli altri modi QMP conserva i
blocchi dei due dispositivi.

Il balloon salva indirizzi fisici guest e maschere di proprietà, ricostruisce
i puntatori e riapplica la marcatura di riuso soltanto alle pagine interamente
consegnate dal guest. Virtio-mem verifica la bitmap esistente e ricrea il
backing delle regioni scollegate prima di riprendere le CPU. Le richieste
ancora nelle code sono eseguite quando la VM torna in esecuzione. La prova
copre la memoria dinamica con QEMU HVF. La verifica 3D resta aperta.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--ripresa-della-memoria-dinamica-hvf)

## Checkpoint accelerato Neptune in una VM di prova

La [patch QEMU](neptune-checkpoint.patch) aggiunge lo stato
`virtio-gpu/neptune` con i contesti Neptune, il contenuto e la
posizione PCI dei blob SHM, i cursori delle code e delle risposte e il grafo
D3D11 del renderer. I worker vengono parcheggiati durante la lettura delle
risorse e riabilitati anche in caso di rifiuto. Il nuovo QEMU ricrea le
mappature e il grafo prima di ricollegare i ring e riprendere la CPU.
Lo stato è limitato a `mode=cpr-reboot` sullo stesso host.
[Riferimento CPR](https://www.qemu.org/docs/master/devel/migration/CPR.html#cpr-reboot)

La [seconda patch](neptune-shared-scanout.patch) integra lo scanout.
Il renderer ricrea la texture condivisa dal grafo e la esporta
con lo stesso blob ID. QEMU riaggancia la risorsa PCI e seleziona lo stesso
scanout attraverso il broker nativo. Il publisher può consegnare l'immagine
salvata mentre la CPU guest è ancora ferma.

La [patch delle texture importate](neptune-shared-aliases.patch) porta
VMState alla versione 3. Prima di leggere i pixel, QEMU parcheggia tutte le
code e attende il completamento del lavoro GPU in ogni contesto. In
ripresa ricrea prima i proprietari e gli export, poi inoltra gli attach
e ricostruisce le texture importate con gli stessi ID. I due contesti
possono importare l'uno dall'altro. Viene conservata anche la revoca
del broker per le risorse che hanno avuto un import attivo.

La [patch della granularità HVF](neptune-hvf-ipa-granule.patch) usa la
dimensione IPA configurata dall'acceleratore per validare offset e
dimensioni del BAR. Il profilo accelerato Windows usa pagine IPA da
4 KiB anche su un host con pagine da 16 KiB. La prova isolata riprende
i blob collocati a offset da 4 KiB con entrambi i renderer e il publisher
nativo. Il desktop Windows raggiunge il controllo degli export staccati
dal contesto creatore.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--checkpoint-di-windows-accelerato-e-granularità-hvf)

La [patch degli export staccati](neptune-detached-exports.patch) porta
VMState alla versione 4. Se il creatore stacca un export HOST3D o termina
il suo contesto, QEMU salva il backing SHM globale dopo il completamento
del lavoro GPU.
Ripristina l'intera estensione arrotondata alla pagina host richiesta da
DXMT, riaggancia i contesti consumatori e conserva l'esclusione dallo
scanout nativo. Il grafo D3D11 conserva gli alias per cui il worker ha
ancora un attachment valido.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--checkpoint-degli-export-staccati-dal-creatore)

La [patch del contesto GDI](neptune-virgl-copy-context.patch) porta
VMState alla versione 5. Windows usa un contesto VirGL2 per copiare
superfici durante l'avvio e poi le scollega. QEMU può ricreare l'identità
del contesto quando ha eseguito solo copie e tutte le risorse sono state
rilasciate. Gli altri comandi, gli errori del renderer e gli attachment
ancora vivi impediscono la cattura di quel contesto.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--ripresa-del-contesto-di-copia-gdi)

Al comando di build aggiungi `--neptune-renderer` con l'output della
[ricetta del renderer](../../graphics/renderer/README.md#ricostruzione-e-verifica)
qualificata con la prova draw, `--virgl-generated-include` con la directory
di build che contiene `virgl-version.h`, `--epoxy-include` con gli header
GL ed EGL di libepoxy e `--egl-include` con gli header di piattaforma EGL.
Su questo Mac sono stati usati gli header libepoxy 1.5.10, commit
`c84bc9459357a40e46e2fec0408d04fbdde2c973`. Il generatore
`src/gen_dispatch.py --header --no-source --outputdir=include/epoxy
registry/egl.xml registry/gl.xml` produce gli header mancanti.
La ricetta valida i [pin QEMU e dell'ABI](neptune-checkpoint.json), i digest
della coppia renderer/server e lo schema VMState.

Nel profilo di prova, imposta `PERP_NEPTUNE_VMSTATE=1`,
`PERP_NEPTUNE_CHECKPOINT_D3D11=1` e `RENDER_SERVER_EXEC_PATH` con il worker
della candidata in entrambi i processi QEMU. Per lo scanout usa il normale
display accelerato con `PERP_NEPTUNE_SCANOUT_BROKER=1` e publisher nativo.
Il salvataggio rifiuta code in attesa, cursori grafici attivi e scanout
fuori formato. La prova usa `virtio-ramfb-gl`, due contesti che importano
texture DXMT l'uno dall'altro e una risorsa separata per il display. Il
trasporto nativo verifica le identità e conferma la lettura del fotogramma.
Restano da qualificare gli oggetti effettivi del desktop Windows, lo
stato del cursore e la ripresa nella VM principale.
[Evidenze](../../docs/VERIFICATION.md#14-dicembre--ripresa-di-texture-condivise-tra-due-worker)

## Esperimenti storici con Windows S4

La patch seguente è una candidata per la ripresa interna a Windows. Le
prove S4 restano documentate come storico di SYS-007.

La prima prova M4/Windows ARM64 termina con bugcheck0x1e su
`MRS x8, ERRIDR_EL1` (`0xd5385308`). Il modello ARM comune di QEMU definisce
ERRIDR come costante0 (nessun record RAS), ma questa base HVF non gestisce la
lettura. `hvf-erridr.patch` aggiunge solo la lettura EL1+, lasciando EL0 UNDEF.

La candidata elimina quel sintomo nel successivo campione ma NON rende
funzionante l'ibernazione: nel clone compare bugcheck0x7e/access violation.
Non promuovere la candidata, non abilitare S4/Fast Startup nel prodotto e non
interpretare `hvf_erridr_el1_version=1` come supporto dell'ibernazione.

## Ricostruzione isolata

Servono il sorgente/build QEMU locali e la ricevuta di link che ha prodotto
il QEMU effettivamente installato. Non riutilizzare sorgenti o runtime diversi
per aggirare un rifiuto. La prima base adattata è QEMU10.0.12 UTM/M4, sorgente
HVF SHA256 `f593768ea0fad5ad427b8ad62cc87f48fbc834ee1a3b29764d023ab14b1ac8d8`.
La ricevuta deve riportare l'hash del QEMU canonico corrente.

Per un runtime con la patch WFI già integrata, la ricetta riconosce la
ricevuta con `sourceAfter` e riusa `hvf.c` e `compile-hvf.command.json`
conservati nella stessa directory. Il digest della sorgente e il confronto
delle sezioni del link di riferimento continuano a vincolare la candidata.

```
python3 scripts/rebuild-hvf-erridr.py \
  --source /private/qemu/source --build /private/qemu/build \
  --link-receipt /private/qemu/receipt.json \
  --reference-app /Applications/Perpendicular.app \
  --output /private/new-candidate
```

Lo script verifica tutti i membri del manifesto della base, ricostruisce una
baseline con la ricetta conservata e confronta tutte le sezioni di codice/dati
Mach-O con il QEMU canonico prima di compilare la singola unità HVF modificata.
UUID, firma e metadati di link possono cambiare nel relink; non si dichiara
uguaglianza dell'intero file. Originali, VM e app canonica non vengono modificati.
L'output contiene una app separata firmata, patch/pin nel manifesto, ricevuta e
log privati. Le dipendenze impacchettate devono rimanere quelle della base.

## Evidenze storiche S4

Sul profilo principale .113, il 2 dicembre la stessa ricetta ha superato
il relink e i gate. QEMU è uscito, la riapertura ha raggiunto la ripresa S4
e Windows ha registrato un'eccezione prima di ripiegare sull'avvio completo.
Il dump e il PDB del kernel installato collocano il bugcheck in
`PsSetProcessFaultInformation` durante la gestione di un'eccezione all'avvio
di un thread. [Cronologia verificata](../../docs/VERIFICATION.md#2-dicembre--ripresa-s4-individuata-nella-cronologia).

Il primo esito negativo e il secondo candidato sono registrati in
[VERIFICATION.md](../../docs/VERIFICATION.md#30-ottobre--prima-prova-ibernazione-e-bugcheck)
e SYS-007; nessuna qualifica generale e nessuna misura di ripresa riuscita.
