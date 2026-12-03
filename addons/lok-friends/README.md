# LOK Digital — sfide tra amici

Il collegamento Windows **LOK - Sfide giornaliere** apre la copia con profilo `LOKDailyTest/LOK`. **Rigenera puzzle** sostituisce la terna attiva. Riaprire una sfida fa partire il cronometro da zero e mostra i tentativi completati della stessa griglia.

Il puzzle 2 usa il profilo difficile originale con la stessa chiamata al generatore, lo stesso seme e le opzioni del menu. I puzzle 1 e 3 assemblano griglie più ampie a ritroso con le operazioni native di posizionamento per LOK, TLAK e TA. La selezione ammette solo tessere a strato singolo e lettere che limitano i poteri a queste tre parole.

La ricerca applica parole ed effetti alle tessere ancora visibili e memorizza la soluzione minima di ogni stato. Ogni soluzione minima richiede poteri diversi e passa per almeno tre decisioni rilevanti nella 1 e cinque nella 3, prima delle ultime due mosse. Le alternative possono proseguire e poi bloccarsi oppure costare almeno due mosse aggiuntive. La 1 richiede almeno sette mosse e tre parole inizialmente bloccate. La 3 richiede almeno nove mosse e cinque parole inizialmente bloccate. Se i tentativi casuali esauriscono il budget, viene rigenerato e ricontrollato uno dei semi di riserva già qualificati.

## Compilazione e installazione

Eseguire `build.ps1` in Windows PowerShell con la build Windows di LOK Digital 1.0.1 (16728078) e il file `lib/net40/Mono.Cecil.dll` dal [pacchetto Mono.Cecil 0.11.6](https://www.nuget.org/packages/Mono.Cecil/0.11.6). Lo script controlla gli hash del compilato originale, del runtime Unity e di Cecil. Produce i due file locali in una nuova cartella, sullo stesso volume della copia se si installa.

```powershell
.\build.ps1 -OriginalGame $original -Cecil $cecilDll -OutputDirectory $output
```

Passare anche `-ChallengeGame $copy` per installare nella copia chiusa. Per aggiornare una copia su cui è già presente la modalità, passare `-PreviousBuild $previous` con la cartella dei due file effettivamente installati. Lo script controlla l'identità del profilo separato, confronta gli output e conserva i file sostituiti. La copia compatibile usa `LOKDailyTest` al posto di `IcedropGames` nei due file Unity `LOK_Data/app.info` e `LOK_Data/globalgamemanagers`, agli offset 0 e 1304.

Il record locale è `FriendChallenges.txt`. Al primo accesso alle sfide, la migrazione conserva il seme e i tempi della seconda griglia. Il record precedente con i tempi delle tre griglie viene copiato in `FriendChallenges.txt.before-hard-update`. I file del gioco e i risultati personali restano sulla macchina.
