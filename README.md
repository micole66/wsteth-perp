# wstETH/ETH Perp — leva fino a 1000x su Arbitrum

Perpetual a marginazione isolata sul rapporto **wstETH/ETH** (prezzo = quanti ETH vale 1 wstETH, es. `1,20`).
Long = long wstETH / short ETH (guadagni se il rapporto sale). Short = short wstETH / long ETH (guadagni se scende).
Collaterale: ETH nativo (wrappato in WETH dal contratto), WETH o wstETH. Leva da 1x a **1000x, mai oltre**.

| Cartella | Contenuto |
|---|---|
| `contracts/` | Foundry: `PriceOracle.sol`, `WstETHPerpMarket.sol`, mock per testnet, test, script di deploy |
| `keeper/` | Keeper off-chain (TypeScript + viem): liquidazioni, SL/TP, `oracle.update()`, refresh feed mock su Sepolia |
| `frontend/` | Next.js 14 + wagmi + viem + RainbowKit + Tailwind |
| `scripts/export-abi.sh` | Esporta gli ABI da `contracts/out` verso keeper e frontend |

## Reti e indirizzi

| | Arbitrum One | Arbitrum Sepolia |
|---|---|---|
| Chain ID | 42161 | 421614 |
| RPC | https://arb1.arbitrum.io/rpc | https://sepolia-rollup.arbitrum.io/rpc |
| wstETH (bridgato) | `0x5979d7b546e38e414f7e9822514be443a4800529` | mock [`0x3Ac32FF20f96933c74Ec86643e1fF7FA0c5333e6`](https://sepolia.arbiscan.io/address/0x3Ac32FF20f96933c74Ec86643e1fF7FA0c5333e6) |
| WETH | `0x82aF49447D8a07e3bd95BD0d56f35241523fBab1` | mock WETH9 [`0xFe560D85A44e0cFf3E0A614497691095E9B359E9`](https://sepolia.arbiscan.io/address/0xFe560D85A44e0cFf3E0A614497691095E9B359E9) |
| Chainlink wstETH/ETH | `0xb523AE262D20A936BC152e6023996e46FDC2A95D` | mock [`0xA5FBF63f08Db4fbc55F08a36b466021AF5d3e698`](https://sepolia.arbiscan.io/address/0xA5FBF63f08Db4fbc55F08a36b466021AF5d3e698) |
| Chainlink ETH/USD | `0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612` | mock [`0x11Dd59D3cc81F0C358cCAFB5DE8b03037de615E8`](https://sepolia.arbiscan.io/address/0x11Dd59D3cc81F0C358cCAFB5DE8b03037de615E8) |
| L2 Sequencer Uptime Feed | **da fornire** (`SEQUENCER_UPTIME_FEED`) | mock [`0x53588EA1087C997B46979E93B2551851Ee237680`](https://sepolia.arbiscan.io/address/0x53588EA1087C997B46979E93B2551851Ee237680) |
| Uniswap V3 wstETH/WETH 0,01% | **da fornire** (`UNISWAP_V3_POOL`, opzionale) | non presente |
| PriceOracle | non ancora deployato | [`0x7284e886964ED84b8Ef24a5cf523485eAde6CdeB`](https://sepolia.arbiscan.io/address/0x7284e886964ED84b8Ef24a5cf523485eAde6CdeB) |
| WstETHPerpMarket | non ancora deployato | [`0x0936d13ffadA42882950100441a0fD2e0a129B70`](https://sepolia.arbiscan.io/address/0x0936d13ffadA42882950100441a0fD2e0a129B70) |

Nel codice non c'è nessun indirizzo inventato: il sequencer feed e la pool Uniswap di Arbitrum One sono parametri
obbligatori/opzionali dello script di deploy. Gli indirizzi Arbitrum One non esistono su Sepolia, quindi lì lo script
deploya token e feed mock compatibili con Chainlink (con faucet pubblico per il wstETH mock).
Deploy Sepolia attuale: blocco 12261736, dettagli in `contracts/deployments/arbitrum-sepolia.json`.

Deploy Arbitrum One attuale (blocco 529707463, dettagli in `contracts/deployments/arbitrum-one.json`):
[PriceOracle](https://arbiscan.io/address/0x56579a8d46065CB4C27959FCcEC205D03Db1Dd0a),
[WstETHPerpMarket](https://arbiscan.io/address/0x5eCe8F1b6C90c075cDa34340D2d3A738eB03D364).
Sequencer Uptime Feed `0xFdB631F5EE196F0ed6FAa767959853A9F217697D` (documentazione Chainlink) e pool Uniswap V3
wstETH/WETH 0,01% `0x35218a1cbaC5Bbc3E57fd9Bd38219D37571b3537` (`UniswapV3Factory.getPool`), entrambi verificati on-chain.
Codice non auditato: il mercato parte senza liquidità LP.

## Formule

Notazione: `E` = prezzo d'ingresso, `P` = prezzo corrente, `L` = leva, `M` = margine in ETH, `S = M·L` = size (notional in ETH).
Tutti i valori on-chain sono in WAD (1e18).

- **Margine**: collaterale WETH → `M = amount`; collaterale wstETH → `M = amount · P_oracle`.
- **Leva massima dinamica**: `M ≤ 0,1 ETH → 1000x`, `M ≤ 1 ETH → 200x`, altrimenti `50x`. `MAX_LEVERAGE = 1000` è una costante hard-coded.
- **Prezzo d'ingresso**: prezzo oracolo validato al momento dell'apertura, con controllo di slippage (`acceptablePrice`) e `deadline`.
- **PnL**: `PnL = (P − E) · S / E` per i long, `PnL = (E − P) · S / E` per gli short.
- **Funding**: `rate_8h = clamp(imbalance · fundingRateFactor + driftPremiumRate, ±0,5%)` con `imbalance = (OI_long − OI_short)/(OI_long + OI_short)`.
  Rate positivo: pagano i long, ricevono gli short. Accrual continuo pro-rata su intervalli di 8 ore (`FUNDING_INTERVAL`):
  `funding_pos = S · (index_now − index_open)`.
  `driftPremiumRate` di default = `0,0032%/8h ≈ 3,5%/anno`: compensa il drift naturale di wstETH/ETH (+3-4%/anno da reward di staking), che altrimenti renderebbe i long un carry trade gratuito contro le LP.
- **Fee**: apertura `0,05% · S`, chiusura `0,05% · S`. Il 20% di ogni fee va all'insurance fund, l'80% alle LP.
- **Equity**: `Eq = M + PnL − funding`.
- **Maintenance**: `MM = 0,05% · S + 0,5% · M` (maintenance margin + fee di liquidazione).
- **Prezzo di liquidazione** (equity = MM):
  - long: `P_liq = E · (1 − (M − 0,5%·M − funding)/S + 0,05%)` = `E · (1 − 1/L + mm)` con `mm = 0,05% + 0,5%/L`
  - short: `P_liq = E · (1 + (M − 0,5%·M − funding)/S − 0,05%)` = `E · (1 + 1/L − mm)`
- **Distanza di liquidazione** a funding zero: `1/L − 0,05% − 0,5%/L`. Esempi: 1x ≈ 99,45%, 100x ≈ 0,945%, 200x ≈ 0,4475%, **1000x ≈ 0,0495%**.
  Quindi **con 1000x, un movimento dello 0,1% contro di te ti liquida** (basta circa lo 0,05%).
- **Chiusura**: `payout = M + PnL − funding − fee_chiusura` (pagato nel token del collaterale; ETH nativo se richiesto).
- **Liquidazione** (`liquidate(id)`, permissionless, solo totale): se `Eq(P_TWAP5m) < MM`. Il liquidatore riceve `0,5% · M`
  (se l'equity residua lo copre), il resto dell'equity va all'insurance fund. Bad debt (`Eq < 0`) coperto prima dall'insurance fund, poi dalle LP.
- **Valore pool LP**: `liquidità − PnL aggregato non realizzato dei trader`. Esposizione netta `|OI_long − OI_short| ≤ maxNetExposureBps · poolValue`.

## Oracolo (`PriceOracle.sol`)

1. **Sequencer Uptime Feed**: se il sequencer è down, o è tornato up da meno di **3600 s**, aperture, liquidazioni ed esecuzioni SL/TP sono bloccate (`checkSequencer`). Le chiusure volontarie restano possibili.
2. **Chainlink wstETH/ETH** come prezzo principale, con controllo di staleness (`wstethEthMaxStaleness`), round incompleti e prezzi ≤ 0.
3. **Circuit breaker**: se il nuovo prezzo devia più del **2%** dall'ultimo prezzo registrato (stesso blocco/update), il breaker scatta e blocca tutto fino al reset dell'owner (o fino al cooldown). Chiunque può chiamare `tripBreaker()` se le condizioni sono verificate.
4. **Uniswap V3 wstETH/WETH 0,01%** (opzionale): TWAP 5 minuti della pool. Se configurata, fa da sanity check (deviazione max **0,5%** da Chainlink, altrimenti revert) e da **fallback** quando Chainlink fallisce o è stale, a patto che sia entro 0,5% dall'ultimo prezzo Chainlink valido.
5. **TWAP 5 minuti** (`twap()`): ogni `update()` registra il prezzo in un ring buffer; le liquidazioni usano il TWAP, non lo spot. Il keeper chiama `update()` periodicamente.
6. **ETH/USD** solo per visualizzare valori in USD.

### Staleness: perché non 60 s su mainnet
Il feed Chainlink wstETH/ETH su Arbitrum ha heartbeat di 24 h e deviation threshold dello 0,5%: on-chain l'ultimo update
risultava vecchio di ore. Con un limite fisso di 60 s il mercato sarebbe sempre bloccato. La staleness è quindi
configurabile per feed: **60 s su Sepolia/test** (feed mock aggiornati dal keeper), **25 h di default su Arbitrum One**
(`WSTETH_ETH_MAX_STALENESS`). Il rischio residuo (prezzo fermo fino a 0,5% di deviazione) è il motivo per cui la pool
Uniswap come sanity check è fortemente consigliata in produzione.

## Rischi

- **Leva estrema**: a 1000x la liquidazione avviene con un movimento di circa lo 0,05%. Il rapporto wstETH/ETH è poco volatile, ma un singolo aggiornamento Chainlink (deviation threshold 0,5%) può spostare il prezzo oltre il prezzo di liquidazione: chi è a leva alta perde l'intero margine in un solo update.
- **Bridge wstETH**: su Arbitrum il wstETH è un token bridgato da Ethereum (gateway canonico Arbitrum di Lido). Exploit del bridge, upgrade malevolo dei contratti del gateway o una pausa possono rendere il wstETH su Arbitrum non rimborsabile o farlo scambiare a sconto rispetto al rapporto Chainlink (che misura il rapporto su L1). Il collaterale wstETH e la liquidità LP in wstETH ne sono esposti. La UI mostra un avviso permanente.
- **Oracolo**: il feed wstETH/ETH riflette il tasso di cambio di Lido (`stEthPerToken`), non il prezzo di mercato. In caso di depeg di mercato (bridge, slashing, coda di prelievi) il prezzo oracolo può divergere dal prezzo reale; la pool Uniswap come sanity check limita questo rischio. Heartbeat 24h: vedi sopra.
- **Sequencer Arbitrum**: con il sequencer down nessuno può liquidare; dopo il ripristino, il grace period di 3600 s ritarda aperture e liquidazioni. Durante questo tempo il prezzo può muoversi e generare bad debt.
- **Controparte LP**: le LP sono la controparte di tutti i trader. Limiti: OI massimo per lato, esposizione netta massima rispetto al valore della pool, insurance fund. Il bad debt oltre l'insurance fund ricade sulle LP.
- **Keeper**: le liquidazioni dipendono dalla presenza di keeper. `liquidate()` è permissionless e premia lo 0,5% del margine.
- **Admin**: l'owner (`Ownable2Step`) può modificare parametri di rischio/funding (entro limiti hard-coded), pausare, resettare il breaker e configurare la pool Uniswap. In produzione usa un multisig + timelock.
- **Codice non auditato**: questo progetto non ha audit di sicurezza. Non usarlo su mainnet con fondi reali prima di un audit indipendente.

## Sicurezza

- Nessun `tx.origin`; `ReentrancyGuard` su tutte le funzioni con trasferimenti; checks-effects-interactions (stato aggiornato prima di ogni transfer/unwrap); `SafeERC20`.
- `Pausable` (guardian può pausare, solo l'owner riprende); `Ownable2Step`.
- Leva validata due volte: `leverage ∈ [1, 1000]` e `leverage ≤ maxLeverageFor(margin)`.
- Test di reentrancy con un contratto attaccante che rientra via `receive()` su close, liquidate e open.

## Contratti

```bash
cd contracts
forge build
forge test                          # unit + fuzz (fork test saltato senza RPC)
ARBITRUM_RPC_URL=https://arb1.arbitrum.io/rpc forge test   # include il fork di Arbitrum One
```

I test coprono: apertura/chiusura a 1x, 100x, 1000x (WETH, ETH nativo, wstETH), limiti di leva per tier e mai > 1000x,
PnL long/short, liquidazione long/short e formule del prezzo di liquidazione, oracolo stale, sequencer down e grace
period di 3600 s, circuit breaker 2%, sanity check e fallback Uniswap, funding e drift, SL/TP, cap di OI ed esposizione,
fee e insurance fund, pausa, liquidità LP, reentrancy, fuzzing su leva e size. Il fork usa i token e i feed reali di
Arbitrum One (il sequencer feed è simulato con `vm.mockCall`, perché il suo indirizzo non è stato fornito).

### Deploy Arbitrum Sepolia

```bash
cd contracts
export ARBITRUM_SEPOLIA_RPC_URL=https://sepolia-rollup.arbitrum.io/rpc
forge script script/DeployArbitrumSepolia.s.sol --rpc-url arbitrum_sepolia --broadcast --private-key $DEPLOYER_PRIVATE_KEY
# indirizzi in contracts/deployments/arbitrum-sepolia.json
```
Variabili opzionali: `KEEPER_ADDRESS` (updater dei feed mock, default = deployer), `WSTETH_ETH_MAX_STALENESS` (default 60),
`SEED_LIQUIDITY_ETH` (default 0,02 ETH), `SEED_LIQUIDITY_WSTETH` (default 1000 wstETH mock).

### Deploy Arbitrum One

```bash
export ARBITRUM_RPC_URL=https://arb1.arbitrum.io/rpc
export SEQUENCER_UPTIME_FEED=0x...   # Chainlink L2 Sequencer Uptime Feed di Arbitrum (obbligatorio)
export UNISWAP_V3_POOL=0x...         # pool wstETH/WETH 0,01% (opzionale, consigliata)
export OWNER=0x...                   # multisig
forge script script/DeployArbitrumOne.s.sol --rpc-url arbitrum --broadcast --verify --private-key $DEPLOYER_PRIVATE_KEY
```
Lo script verifica che il sequencer feed e la pool rispondano e che la pool contenga esattamente wstETH e WETH.

## Keeper

```bash
cd keeper && npm install && cp .env.example .env   # imposta KEEPER_PRIVATE_KEY
npm start          # loop continuo
npm run once       # un solo giro
```
A ogni giro: (Sepolia) aggiorna i feed mock per non farli diventare stale, chiama `oracle.update()` per alimentare il
TWAP, controlla pausa e sequencer, scansiona tutte le posizioni aperte (`getOpenPositionIds`, paginato),
liquida quelle con `isLiquidatable` e chiude quelle con SL/TP raggiunti (`executeStopLossTakeProfit`). Ogni tx viene
simulata prima dell'invio, quindi le chiamate che revertirebbero non costano gas. Senza chiave gira in sola lettura.
Con `MOCK_PRICE_MODE=random` su Sepolia applica una random walk di pochi bps al feed mock per testare il keeper.

## Frontend

```bash
cd frontend && npm install && cp .env.example .env.local   # incolla gli indirizzi da contracts/deployments/arbitrum-sepolia.json
npm run dev        # http://localhost:3000
```
wagmi è configurato con Arbitrum Sepolia (421614) e Arbitrum One (42161). Funzioni: coppia fissa wstETH/ETH, grafico
del rapporto (round del feed + campioni live), slider leva 1x-1000x con warning rosso sopra 100x e il messaggio
"Con 1000x, un movimento dello 0,1% contro di te ti liquida", card con size, prezzo d'ingresso, prezzi di liquidazione,
margine, fee e PnL per ±0,1%, bottoni Apri Long / Apri Short, lista posizioni con Chiudi e SL/TP, stato di oracolo,
sequencer, circuit breaker e funding, avviso sul rischio bridge, faucet per i token mock su Sepolia.
L'ETH nativo viene inviato a `openPositionETH`, che lo wrappa in WETH.

### Test locale end-to-end (anvil)
```bash
anvil --chain-id 421614 --block-time 1
cd contracts && DEPLOYMENT_FILE=./deployments/local.json forge script script/DeployArbitrumSepolia.s.sol \
  --rpc-url http://127.0.0.1:8545 --broadcast --private-key <chiave anvil #0>
cd ../keeper && DEPLOYMENT_FILE=../contracts/deployments/local.json RPC_URL=http://127.0.0.1:8545 KEEPER_PRIVATE_KEY=<chiave anvil #0> npm start
cd ../frontend   # .env.local: NEXT_PUBLIC_ARBITRUM_SEPOLIA_RPC_URL=http://127.0.0.1:8545, indirizzi da local.json,
                 # NEXT_PUBLIC_ENABLE_TEST_WALLET=true (connettore "Mock" con un account anvil sbloccato, solo in locale)
npm run dev
```

## Deploy gratuito (GitHub Pages + GitHub Actions)

Tutto gratis su un repo pubblico, senza piani a pagamento:

- **Frontend**: `.github/workflows/pages.yml` esporta Next.js come sito statico (`STATIC_EXPORT=true`) con gli indirizzi
  di `contracts/deployments/arbitrum-sepolia.json` e lo pubblica su GitHub Pages. Attivazione: Settings → Pages →
  Source = *GitHub Actions*. Facoltativo: variabile di repo `WALLETCONNECT_PROJECT_ID` (piano free di WalletConnect Cloud);
  i wallet injected (MetaMask, Rabby) funzionano anche senza.
- **Keeper**: `.github/workflows/keeper.yml` esegue `npm run once` ogni 5 minuti (cron GitHub, best effort: può tardare).
  Serve il secret di repo `KEEPER_PRIVATE_KEY` (wallet solo testnet, owner dei feed mock). Per stare dentro la
  frequenza del cron, su Sepolia la staleness dei feed mock è impostata a 3600 s (`oracle.setStaleness(3600, 3600)`).
  Per liquidazioni a bassa latenza su mainnet il keeper va eseguito in continuo (`npm start`) su un server.
- **CI**: `.github/workflows/ci.yml` esegue `forge test` (incluso il fork di Arbitrum One via RPC pubblico), typecheck del
  keeper e build del frontend.
