# Perpendicular Desktop

Perpendicular apre il desktop di Windows 11 ARM64 in un'unica finestra sul Mac. A Windows spento, premi **Avvia Windows** al centro. La stessa finestra mostra il desktop quando è pronto. In alto a destra, l'ingranaggio apre le impostazioni e il pulsante di alimentazione permette di spegnere Windows.

Chiudi la finestra o premi **⌘Q** con Windows in esecuzione per mettere in pausa la sessione. Riapri Perpendicular per riprendere le stesse finestre. La sessione resta nella RAM del Mac e termina se il Mac viene riavviato. Per un arresto completo usa **Spegni Windows**.

Avvia le app dal menu Start di Windows. Puoi ridimensionare la finestra, spostarla su un altro monitor Mac o usarla a schermo intero. Le preferenze di processori e RAM, le cartelle condivise e il relay VPN si gestiscono da Impostazioni. In **Impostazioni → Generali → Lingua**, scegli Italiano, English o Sistema per seguire macOS. Le opzioni di compatibilità e recupero sono nel menu Perpendicular → Schermo.

L'app ordinaria è in `/Applications/Perpendicular.app`. La build riusa il runtime grafico qualificato e conserva la selezione della VM locale.

- [Regole di lavoro](AGENTS.md)
- [Problemi aperti](docs/KNOWN_ISSUES.md)
- [Requisiti e piano](docs/RESTART_PLAN.md)
- [Attività e stato](docs/TODO.md)
- [Implementazione e manutenzione](docs/IMPLEMENTATION.md)
- [Diario delle verifiche](docs/VERIFICATION.md)
- [Componenti e prove ritirati](docs/RETIRED_EXPERIMENTS.md)

## Build e aggiornamento completi

Prima del primo rebuild su ciascun Mac eseguire `python3 scripts/sign-macos.py --setup` per la [firma locale persistente](docs/LOCAL_SIGNING.md). Eseguire `zsh scripts/build-guest.sh`, poi `zsh scripts/build-macos.sh`. Installare con `python3 scripts/install-macos.py` soltanto dopo arresto normale di Windows e uscita dall’app.
Su ogni macchina, prima di una nuova diagnosi o consegna, allineare sorgenti,
bundle canonico, runtime effettivo e componenti Windows alle correzioni già
condivise: è una regola obbligatoria in [AGENTS.md](AGENTS.md). Il pull e la sola
versione del frontend non bastano. La build standard e la copia del runtime
rifiutano payload OpenGL privi delle patch richieste da
`graphics/opengl/requirements.json`, verificando anche gli hash delle sei DLL.
Il controllo finale vale anche con `SKIP_RUNTIME=1`. Se viene segnalato uno
scarto, riusare la ricetta già documentata in
[graphics/opengl/README.md](graphics/opengl/README.md) per il profilo compatibile,
confezionare le librerie corrette e completarne installazione/verifica Windows.
Il controllo della build verifica il bundle; non aggiorna automaticamente la VM.
La build macOS conserva/verifica il runtime grafico qualificato e confeziona un
server Samba privato con librerie e dipendenze fissate tramite SHA256 in
`guest/samba-runtime.json`. I download ufficiali Homebrew sono estratti nella
cache privata senza installare Homebrew o servizi di sistema. Il pacchetto
è autonomo: non richiede Samba sul computer di destinazione.

La VM raggiunge il server autenticato soltanto tramite il proprio indirizzo
privato; il processo host ascolta sul loopback, senza condivisioni sulla LAN.
SMB3 e cifratura sono obbligatori, con credenziali casuali specifiche della VM,
distinte dalla password dell'account Mac. Windows usa il proprio client SMB e
mantiene Desktop, Documenti, Download, Immagini, Musica e Video nei normali
percorsi del profilo tramite collegamenti directory; nessuna unità aggiuntiva.

`bootstrap-guest.py` include gli helper nel CD; il setup prepara l'attività
limitata al solo utente installante e alla selezione dei sei ID. La migrazione
preserva le directory locali precedenti tramite rinomina, senza copiare i file
Mac. Disattivando una cartella vengono ripristinati i file Windows conservati.
I componenti precedenti vengono soltanto recuperati/disinstallati; driver e
client filesystem aggiuntivi non fanno parte della nuova distribuzione.
Per rendere subito visibili anche le modifiche fatte direttamente dal Mac, il server non concede lease/oplock e gli helper azzerano tre cache temporizzate dei metadati SMB Windows. I valori originali vengono ripristinati quando tutte le cartelle sono disattivate; questo criterio può influire sulle prestazioni, non misurate qui.
La selezione delle cartelle non impone più una politica RAM. La migrazione
mantiene i limiti correnti finché l'utente non li modifica.
