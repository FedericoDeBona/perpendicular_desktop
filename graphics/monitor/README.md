# Monitor del desktop corrente

Perpendicular espone un solo monitor virtuale. Windows segue la finestra Mac e lo schermo intero attraverso la [sequenza di ridimensionamento](../driver/custom-resolution.md), con il driver ufficiale e le protezioni attive.

`HostDisplay` legge dimensioni fisiche CoreGraphics e UUID del monitor scelto. Il runtime che dichiara `primary_monitor_metadata=1` riceve questi metadati all’avvio. `primary-monitor.patch` conserva dimensioni fisiche, origine e frequenza di `QemuUIInfo` quando cambia il raster; QEMU annuncia i millimetri nell’EDID e deriva dall’UUID un seriale numerico a 32 bit. Il seriale non conserva tutto l’UUID né garantisce assenza di collisioni.

I millimetri EDID non impongono le preferenze DPI Windows. La risoluzione e la scala vanno lette nel guest prima di usare una trasformazione condivisa. Non sono implementati da questa patch hotplug, monitor N+1 o supporto completo fra scale diverse.

`consumer-demand.patch` conserva una sola richiesta scanout pendente quando il consumer è assente o non ha slot, e richiede un’immagine fresca al ritorno della capacità. Pump, ACK e lease continuano a essere gestiti; il reset scarta la domanda della vecchia selezione. Non controlla il lavoro di rendering Windows né abilita catture individuali.

`scripts/rebuild-native-monitor.py` e `scripts/rebuild-local-graphics.py` sono adattatori di basi specifiche, con input e hash vincolati. Producono copie private, non qualificano il risultato nell’app e non sono una ricostruzione universale del QEMU attuale. Non eseguirli sulla base corrente presumendo di preservarne automaticamente tutte le patch. Il runtime effettivamente in uso e i relativi hash sono nel [piano](../../docs/RESTART_PLAN.md).

I controlli C degli header e della domanda del consumer verificano logica circoscritta, senza avviare Windows. Le vecchie directory `.build/native-monitor-*`, i tentativi di ricompilazione e le geometrie superate sono rimossi dalle istruzioni operative; risultati, errori e verifiche guest rimangono nel [diario](../../docs/VERIFICATION.md) e nella [guida storica](https://github.com/FedericoDeBona/perpendicular_desktop/blob/3589194/graphics/monitor/README.md).

## Compatibilità della console primaria

Nelle VM esistenti, `mixedDisplays: true` in `machine.json` conserva il sottosistema PCI 1101 della GPU primaria per il driver già installato. Il frontend presenta una sola uscita. `mixed-display-identity.patch` e la ricetta corrispondente riproducono l'identità delle release esistenti.

Il comando Windows `display-topology` legge la topologia. Il bridge applica la risoluzione e la scala esclusivamente all'unica uscita attiva, verifica il risultato e lascia a Windows la gestione della barra delle applicazioni.

Il percorso con uscite dedicate alle singole app è ritirato. Le ricette e i pin precedenti restano legati alle release del runtime che li contengono. [Diario](../../docs/VERIFICATION.md#27-ottobre--raster-degli-schermi-seamless-e-area-utile-mac-0218).
