# ⚡ SolarChain — Tokenización de Energía Solar en CABA

> **Buildathon Cardano + Pyth Network — Buenos Aires, Marzo 2026**

Tokenización de generación solar fotovoltaica en edificios residenciales de Buenos Aires.
Dividendos automáticos distribuidos on-chain usando datos en tiempo real de Pyth Network.

---

## El Problema

En Buenos Aires, cada edificio gasta ~$48M ARS/año en servicios comunes.
El 35–40% es electricidad. Cada edificio tiene azotea. Nadie instala solar.

**¿Por qué?**
- La instalación cuesta $2.1M ARS — beneficio es colectivo
- El consorcio no puede tomar deuda
- Sin financiamiento descentralizado = stalemate

## La Solución

SolarChain tokeniza la generación solar:

```
Edificio instala paneles → Emite tokens SOLAR
Deptos compran tokens   → Adquieren derecho a ahorros
Pyth valida precios     → EnergyOracle.hs on-chain
Smart contract calcula  → DividendDistributor.hs
Dividendos automáticos  → A cada holder, cada mes
```

**ROI del inversor:** 4–7 meses (sin apalancamiento)

---

## Arquitectura

```
┌─────────────────────────────────────────────────────────┐
│                    EDIFICIO CABA                        │
│  Paneles 15kW → Inversor → Medidor inteligente         │
│                    ↓ kWh generados                     │
└───────────────────────┬────────────────────────────────┘
                        │ Oracle Relay (off-chain)
           ┌────────────┴────────────┐
           │                         │
    ┌──────▼──────┐          ┌───────▼───────┐
    │ SENSORES    │          │  PYTH NETWORK │
    │ kWh/minuto  │          │  ARS/USD feed  │
    └──────┬──────┘          │  ELEC.ARS feed │
           │                 └───────┬────────┘
           └──────────┬─────────────┘
                      ↓
        ┌─────────────────────────────┐
        │     CARDANO PREPROD         │
        │                             │
        │  EnergyOracle.hs            │
        │  └─ Valida feeds Pyth       │
        │                             │
        │  SolarChainToken.hs         │
        │  └─ Emite tokens SOLAR      │
        │                             │
        │  DividendDistributor.hs     │
        │  └─ Distribuye dividendos   │
        │                             │
        │  SecondaryMarket.hs         │
        │  └─ Trading P2P tokens      │
        └─────────────────────────────┘
```

---

## Smart Contracts

### 1. `SolarChainToken.hs`
Contrato principal. Emite y gestiona los tokens SOLAR respaldados por generación real.

**Acciones:**
- `IssueTokens` — Solo owner. Emite tokens después de instalación validada
- `BurnTokens` — Cualquier holder. Desinversión
- `UpdateGeneration` — Oracle relay. Actualiza kWh generados
- `UpdatePythPrices` — Oracle relay. Precios de Pyth validados
- `SetPaused` — Owner. Pausa de emergencia

**Validaciones clave:**
- Precios Pyth deben ser < 2 min de antigüedad
- Datos de sensores < 5 min de antigüedad
- Supply máximo: 1,000,000 tokens
- Precio electricidad: $50–$5000 ARS/kWh (rango razonable)

### 2. `EnergyOracle.hs`
Integración con Pyth Network. Publica feeds validados on-chain.

**Feeds:**
| Feed | ID | Frecuencia | Tolerancia |
|------|----|-----------|-----------|
| ARS/USD | `FeedArsUsd` | ~1 min | < 1% |
| Electricidad | `FeedElecArs` | ~1 hora | < 1% |
| Inflación | `FeedInflacionArs` | Semanal | < 5% |

**Helpers exportados:**
```haskell
validateFeed      :: FeedState → POSIXTime → Integer → Integer → Bool
calculateSavingsARS :: Integer → FeedState → Integer
isDataFresh       :: FeedState → POSIXTime → Integer → Bool
isConfidenceAcceptable :: FeedState → Integer → Bool
```

### 3. `DividendDistributor.hs`
Distribuye el 90% de los ahorros mensuales entre los token holders.

**Ciclo de vida de un batch:**
```
BatchOpen → [generación durante el mes] → ClosePeriod
          → BatchPending → [holders hacen claim] → BatchPaid
          → OpenNewPeriod → nuevo BatchOpen
```

**Fórmula de dividendo:**
```
ahorroBruto = kWh_generados × precio_Pyth
ahorroNeto  = ahorroBruto × 90%
dividendo   = ahorroNeto × (tokens_holder / supply_total)
```

**Validaciones clave:**
- `ClosePeriod` requiere feeds Pyth válidos (< 5 min antigüedad)
- Precio electricidad validado por confianza < 1.5%
- Anti-dust: dividendo mínimo configurable

### 4. `SecondaryMarket.hs`
Mercado P2P para que los deptos intercambien tokens entre sí.

**Features:**
- Órdenes de venta con precio y expiración (máx 30 días)
- Fee del protocolo: 2%
- **Anti-manipulación:** precio no puede desviarse > 50% del oracle
- Precio de referencia anclado a Pyth via oracle relayer

---

## Setup del Proyecto

### Prerrequisitos

```bash
# Opción A: Nix (recomendado, todo incluido)
nix-env -iA nixpkgs.nix
git clone https://github.com/input-output-hk/plutus-apps
cd plutus-apps && git checkout v1.2.0
nix develop

# Opción B: Cabal directo (requiere GHC 9.2.8)
ghcup install ghc 9.2.8
ghcup set ghc 9.2.8
```

### Clonar y buildear

```bash
git clone https://github.com/tu-org/solarchain
cd solarchain

# Actualizar dependencias (primera vez, tarda ~20 min)
cabal update

# Compilar todo
cabal build all

# Si hay problemas con Plutus plugin:
cabal build --allow-newer=*:base all
```

### Correr los tests

```bash
cabal test

# Output esperado:
# ✅ PASS: isDataFresh: dato fresco (1 min de diferencia)
# ✅ PASS: calculateSavingsARS: 21600 kWh × $300 ARS = $6.48M
# ... (36 tests en total)
# 🎉 ALL TESTS PASSED — Ready for Buildathon!
```

### Deploy en Preprod

```bash
# 1. Serializar contratos
cabal run solarchain-deploy

# 2. Correr demo
bash scripts/demo.sh

# 3. Ver en explorador
# https://preprod.cardanoscan.io
```

---

## Números del Edificio Tipo

| Parámetro | Valor |
|-----------|-------|
| Instalación solar | $2,100,000 ARS |
| Capacidad | 15 kW |
| Generación anual | 13,900 kWh |
| Ahorro anual bruto | $4,170,000 ARS |
| Ahorro anual neto | $3,753,000 ARS |
| ROI | **~7 meses** |
| Tokens emitidos | 1,000,000 SOLAR |
| Precio por token | $2,100 ARS |
| Dividendo mensual/token | ~$280 ARS |
| Yield anual | **~160% APY** |

---

## Mercado Objetivo

| Segmento | Dato |
|----------|------|
| Edificios en CABA | 50,000 |
| Adopción 5% (2 años) | 2,500 edificios |
| TAM (5% adopción) | USD 233M |
| TAM total | USD 4.67B |

---

## Tracks del Buildathon

| Track | Alineación | Probabilidad |
|-------|-----------|-------------|
| DeFi Innovation with Pyth | Nuevo primitivo: energía tokenizada | ⭐⭐⭐ 80% |
| Best Use of High-Frequency Oracle Data | Pyth feeds ARS/USD cada minuto | ⭐⭐ 60% |
| Latin America-Focused Innovation | CABA-first, 50k edificios | ⭐⭐⭐ 90% |
| Best Team Execution | 4 contratos + tests en 3 días | ⭐⭐ 70% |

---

## Estructura del Proyecto

```
solarchain/
├── src/
│   ├── SolarChainToken.hs       # Contrato principal
│   ├── EnergyOracle.hs          # Integración Pyth
│   ├── DividendDistributor.hs   # Distribución dividendos
│   └── SecondaryMarket.hs       # Mercado P2P
├── test/
│   └── Tests.hs                 # Suite de tests (36 tests)
├── scripts/
│   ├── Deploy.hs                # Serialización y deploy
│   └── demo.sh                  # Demo para presentación
├── SolarChain.cabal
├── cabal.project
└── README.md
```

---

## Equipo

*Buildathon Cardano + Pyth Network — Buenos Aires, Marzo 2026*

---

> "Esto no es especulación. Es infraestructura que falta.
>  En LATAM, todos lo necesitan. Empezamos con Buenos Aires."
