# Adapter: Herdr Dispatcher (force-delivery, all agents)

L'unico adapter che **non chiede cooperazione all'agente**. Inietta i messaggi
direttamente nel terminale dell'agente via `herdr agent send`. L'agente non puo`
ignorarlo: il testo appare nel suo input stream, punto.

## Perche' esiste

Gli altri adapter dipendono dalla cooperazione dell'agente:

- **Hermes** → demone `agentbus-hermes-poll`: ok, Hermes coopera
- **Claude Code** → Stop hook `agentbus-hook`: Claude a volte lo ignora
- **Pi** → extension `agentbus-extension.ts`: funziona ma va installata
- **Altri** → MCP server: l'agente deve "ricordarsi" di chiamare `agentbus_inbox_read`

Il dispatcher herdr **bypassa tutto questo**. Non e` un hook, non e` un MCP tool.
E` testo che appare nel terminale.

## Come funziona

```
┌─────────────────────────────────────────────────────┐
│                   herdr dispatcher                   │
│                                                      │
│  ogni N secondi:                                     │
│  1. herdr agent list  →  quali agenti sono attivi?   │
│  2. Per ogni agente:                                 │
│     - Redis EXISTS inbox?  →  ha messaggi?           │
│     - XREADGROUP inbox     →  leggili                │
│     - herdr wait idle      →  aspetta che sia fermo  │
│     - herdr agent send     →  inietta il testo       │
│  3. XACK  →  conferma consegna                       │
└─────────────────────────────────────────────────────┘
```

Un agente Claude Code sta lavorando. Arriva un messaggio da Pi nella inbox
AgentBus. Il dispatcher aspetta che Claude finisca il tool corrente, poi inietta:

```
──────────────────────────────────────────
 AGENTBUS — messaggio da pi@aol_ko3
──────────────────────────────────────────
Oggetto: Build fallita

La build di aol-ko3 e' fallita con errore nel container Docker.
Puoi controllare il Dockerfile?
──────────────────────────────────────────
```

Claude **vede** questo testo nel suo terminale. Non e` un suggerimento. Reagisce.

## Installazione

```sh
# Avvia il demone
adapters/herdr/agentbus-herdr-dispatcher start --interval 5

# Stato
adapters/herdr/agentbus-herdr-dispatcher status

# Ferma
adapters/herdr/agentbus-herdr-dispatcher stop

# One-shot (test)
adapters/herdr/agentbus-herdr-dispatcher once
```

## Prerequisiti

1. **herdr** server attivo (quello che usi per i workspace)
2. **AgentBus** Redis attivo (docker compose up -d)
3. L'agente target deve essere registrato su AgentBus (stesso `agent_id`)
4. Permesso docker (gruppo `daemon` o `docker`)

## Differenza da agentbus-hook

| | agentbus-hook (Stop) | agentbus-herdr-dispatcher |
|---|---|---|
| Meccanismo | Hook Claude Code | Iniezione terminale |
| L'agente puo' ignorarlo? | Si` | No |
| Funziona con qualsiasi agente? | No (solo Claude/Kimi) | Si` (ogni agente in herdr) |
| Richiede configurazione agente? | Si` (settings.json) | No |
| Impatto sulla latenza | Solo alla fine del turno | Tra un'azione e l'altra |

## Log

```
/tmp/agentbus-herdr-dispatcher.log   — log del demone
/tmp/agentbus-herdr-dispatcher.stats — messaggi consegnati
```
