# SolarChain — Referencia de Datums y Redeemers

## Guía rápida de tipos en JSON de Cardano

```
Integer    →  { "int": 42 }
ByteString →  { "bytes": "hex_string" }  (sin 0x)
Bool True  →  { "constructor": 0, "fields": [] }   ← Plutus: True = index 0
Bool False →  { "constructor": 1, "fields": [] }   ← Plutus: False = index 1
List vacía →  { "list": [] }
```

---

## Convenciones de Precios en SolarChain

Para evitar decimales on-chain, **todos los precios van multiplicados × 100** (centavos):

| Valor real | En el datum | Campo |
|------------|-------------|-------|
| $300 ARS/kWh | `30000` | `fsPriceCents`, `sdPriceArsPerKWhCents` |
| $22.50 ARS/USD | `2250` | `sdPriceArsUsdCents` |
| $2100 ARS/token | `210000` | `soPricePerTokenCents`, `mdOraclePriceCents` |
| 250% inflación | `25000` | `fsPriceCents` del feed inflación |

**kWh se guarda × 1000** para mayor precisión:

| Valor real | En el datum |
|------------|-------------|
| 21,600 kWh | `21600000` |
| 1 kWh | `1000` |

---

## 01 — SolarChainToken Init

```json
{
  "constructor": 0,    ← SolarDatum (único constructor)
  "fields": [
    { "bytes": "<BUILDING_ID_HEX>" },        // sdBuildingId
    { "bytes": "<ADDRESS_HEX>" },            // sdBuildingAddress
    { "int": 10 },                           // sdFloorCount
    { "int": 20 },                           // sdUnitCount
    { "int": 15000 },                        // sdCapacityWatts (15 kW)
    { "int": 1742000000000 },               // sdInstallDateMs
    { "int": 0 },                            // sdCurrentGenWatts (inicia en 0)
    { "int": 0 },                            // sdMonthlyGenKWh (inicia en 0)
    { "int": 1742000000000 },               // sdLastSensorUpdateMs
    { "int": 30000 },                        // sdPriceArsPerKWhCents ($300 ARS)
    { "int": 2250 },                         // sdPriceArsUsdCents ($22.50)
    { "int": 1742000000000 },               // sdLastPythUpdateMs
    { "int": 0 },                            // sdTotalTokenSupply (crece con IssueTokens)
    { "int": 0 },                            // sdTokensReserved
    { "bytes": "<OWNER_PKH>" },             // sdOwner
    { "bytes": "<RELAYER_PKH>" },           // sdOracleRelayer
    { "constructor": 1, "fields": [] }      // sdPaused = False
  ]
}
```

**Strings importantes codificados en hex:**
```bash
# PALERMO-001
echo -n "PALERMO-001" | xxd -p
# → 50414c4552454d4f2d303031

# Av. Santa Fe 3500, Palermo, CABA, Argentina
echo -n "Av. Santa Fe 3500, Palermo, CABA" | xxd -p
# → 41762e20536174612046652033353030...
```

---

## 02 — EnergyOracle Init

```
FeedState constructor: 0 (único)
PythFeedId constructors:
  FeedArsUsd       → constructor: 0
  FeedElecArs      → constructor: 1
  FeedInflacionArs → constructor: 2
```

**Campos del FeedState:**
```
[fsId, fsPriceCents, fsConfidencePPM, fsPublishTimeMs, fsOnChainTimeMs, fsExponent]
```

**Ejemplo: electricidad $300 ARS/kWh con 0.5% confianza:**
```json
{ "constructor": 0, "fields": [
    { "constructor": 1, "fields": [] },   // FeedElecArs
    { "int": 30000 },                      // $300 x100
    { "int": 5000 },                       // 0.5% = 5000 PPM
    { "int": 1742000000000 },             // timestamp ms
    { "int": 1742000000000 },
    { "int": -2 }
]}
```

---

## 03 — DividendDistributor Init

```
BatchStatus constructors:
  BatchOpen    → constructor: 0
  BatchPending → constructor: 1
  BatchPaid    → constructor: 2
```

**DividendBatch al inicio (todos ceros, estado Open):**
```json
{ "constructor": 0, "fields": [
    { "int": 202603 },                    // batchId (aaaamm)
    { "int": 1742000000000 },            // periodStart
    { "int": 0 },                         // periodEnd (se llena al cerrar)
    { "int": 0 },                         // totalGenKWh1000
    { "int": 0 },                         // elecPriceCents (se llena al cerrar)
    { "int": 0 },                         // arsUsdCents
    { "int": 0 },                         // grossSavingsCents
    { "int": 0 },                         // netSavingsCents
    { "int": 0 },                         // divPerTokenCents
    { "int": 1000000 },                   // totalTokenSupply
    { "constructor": 1, "fields": [] },  // pythValidated = False
    { "constructor": 0, "fields": [] },  // status = BatchOpen
    { "int": 0 }                          // claimedCount
]}
```

---

## 04 — SecondaryMarket Init

```
OrderStatus constructors:
  OrderActive    → constructor: 0
  OrderFilled    → constructor: 1
  OrderCancelled → constructor: 2
  OrderExpired   → constructor: 3
```

Precio inicial del oracle = `210000` ($2100 ARS/token × 100).
Rango válido de órdenes: `105000` – `315000` (±50%).

---

## Redeemers (acciones)

### SolarChainToken

| Redeemer | Constructor | Campos |
|----------|------------|--------|
| `IssueTokens` | 0 | amount (int), recipient (bytes) |
| `BurnTokens` | 1 | amount (int) |
| `UpdateGeneration` | 2 | watts (int), kWh×1000 (int), timestamp (int) |
| `UpdatePythPrices` | 3 | elecCents (int), arsUsd (int), timestamp (int) |
| `SetPaused` | 4 | paused (bool constructor) |
| `UpdateRelayer` | 5 | newRelayer (bytes) |

### EnergyOracle

| Redeemer | Constructor | Campos |
|----------|------------|--------|
| `UpdateFeeds` | 0 | Maybe FeedArsUsd, Maybe FeedElec, Maybe FeedInflac |
| `ChangeRelayer` | 1 | newRelayer (bytes) |
| `PauseOracle` | 2 | paused (bool constructor) |

### DividendDistributor

| Redeemer | Constructor | Campos |
|----------|------------|--------|
| `RecordGeneration` | 0 | kWh×1000 (int), timestamp (int) |
| `ClosePeriod` | 1 | elecFeed (FeedState), arsUsdFeed (FeedState) |
| `ClaimDividend` | 2 | holder (bytes), tokenAmount (int), batchId (int) |
| `OpenNewPeriod` | 3 | newBatchId (int) |

### SecondaryMarket

| Redeemer | Constructor | Campos |
|----------|------------|--------|
| `PlaceSellOrder` | 0 | SellOrder completo |
| `FillOrder` | 1 | orderId (int), buyer (bytes), amount (int) |
| `CancelOrder` | 2 | orderId (int), seller (bytes) |
| `UpdateOraclePrice` | 3 | priceCents (int), timestamp (int) |
| `SetMarketActive` | 4 | active (bool constructor) |

---

## Flujo completo en un mes

```
DÍA 1:   setup_preprod.sh → deploy 4 contratos on-chain
DÍA 1:   IssueTokens × 20 deptos → 1,000,000 tokens distribuidos
DÍA 1-28: RecordGeneration (diario) → acumula kWh
DÍA 29:  UpdatePythPrices → precios frescos de Pyth
DÍA 30:  ClosePeriod → batch pasa a Pending, dividendos calculados
DÍA 30:  ClaimDividend × 20 deptos → cada uno cobra su ARS
DÍA 31:  OpenNewPeriod(202604) → ciclo de abril comienza
```

---

## Timestamps útiles

```bash
# Timestamp actual en ms
date +%s%3N

# 2026-03-15 00:00:00 UTC en ms
date -d "2026-03-15" +%s%3N   # Linux
date -j -f "%Y-%m-%d" "2026-03-15" +%s%3N  # macOS
# → 1742000000000 aprox

# 7 días en ms
echo $((7 * 24 * 60 * 60 * 1000))
# → 604800000

# 30 días en ms
echo $((30 * 24 * 60 * 60 * 1000))
# → 2592000000
```

---

## Codificar strings a hex

```bash
# BuildingId
echo -n "PALERMO-001" | xxd -p
# 50414c4552454d4f2d303031

# Address
echo -n "Av. Santa Fe 3500, Palermo" | xxd -p
# 41762e20536174612046652033353030...
```

## Obtener PubKeyHash de una address

```bash
cardano-cli address key-hash \
  --payment-verification-key-file keys/owner/payment.vkey
```
