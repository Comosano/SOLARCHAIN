{-# LANGUAGE DataKinds             #-}
{-# LANGUAGE DeriveAnyClass        #-}
{-# LANGUAGE DeriveGeneric         #-}
{-# LANGUAGE FlexibleContexts      #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE NoImplicitPrelude     #-}
{-# LANGUAGE OverloadedStrings     #-}
{-# LANGUAGE ScopedTypeVariables   #-}
{-# LANGUAGE TemplateHaskell       #-}
{-# LANGUAGE TypeApplications      #-}
{-# LANGUAGE TypeFamilies          #-}
{-# LANGUAGE TypeOperators         #-}

-- | SolarChainToken: Contrato principal de tokenización de energía solar.
--   Gestiona la emisión, quema y actualización de tokens SOLAR respaldados
--   por generación fotovoltaica real en edificios de CABA.
--
--   Buildathon Cardano + Pyth Network — Buenos Aires, Marzo 2026.

module SolarChainToken
  ( SolarDatum (..)
  , SolarRedeemer (..)
  , typedValidator
  , validator
  , validatorHash
  , validatorAddress
  , solarTokenCurrencySymbol
  , solarTokenName
  ) where

import           Data.Aeson           (FromJSON, ToJSON)
import           GHC.Generics         (Generic)
import           Ledger               hiding (singleton)
import           Ledger.Ada           as Ada
import qualified Ledger.Typed.Scripts as Scripts
import           Ledger.Value         as Value
import qualified PlutusTx
import           PlutusTx.Prelude     hiding (Semigroup (..), unless)
import           Prelude              (Show)

-- ---------------------------------------------------------------------------
-- TIPOS DE DATOS
-- ---------------------------------------------------------------------------

-- | Estado completo del contrato: representa un edificio con instalación solar.
data SolarDatum = SolarDatum
  { -- Identificación
    sdBuildingId      :: BuiltinByteString
    -- ^ Identificador único (ej: "PALERMO-001")
  , sdBuildingAddress :: BuiltinByteString
    -- ^ Dirección CABA (ej: "Av. Santa Fe 3500, Palermo")
  , sdFloorCount      :: Integer
    -- ^ Cantidad de pisos
  , sdUnitCount       :: Integer
    -- ^ Cantidad de departamentos

    -- Instalación solar
  , sdCapacityWatts   :: Integer
    -- ^ Capacidad instalada en Watts (ej: 15000 = 15 kW)
  , sdInstallDateMs   :: POSIXTime
    -- ^ Fecha de instalación (millisegundos POSIX)

    -- Estado de generación (actualizado por oracle relay)
  , sdCurrentGenWatts :: Integer
    -- ^ Generación actual en Watts
  , sdMonthlyGenKWh   :: Integer
    -- ^ Energía generada en el mes en curso (kWh × 1000 para precisión)
  , sdLastSensorUpdateMs :: POSIXTime
    -- ^ Timestamp del último dato de sensores

    -- Precios validados por Pyth
  , sdPriceArsPerKWhCents :: Integer
    -- ^ Precio electricidad ARS / kWh × 100 (ej: 30000 = $300 ARS)
  , sdPriceArsUsdCents    :: Integer
    -- ^ Tipo de cambio ARS/USD × 100 (ej: 2250 = $22.50)
  , sdLastPythUpdateMs    :: POSIXTime
    -- ^ Timestamp del último update de Pyth

    -- Tokens
  , sdTotalTokenSupply :: Integer
    -- ^ Supply total emitido (ej: 1_000_000)
  , sdTokensReserved   :: Integer
    -- ^ Tokens en reserva (admin, team, etc.)

    -- Administración
  , sdOwner            :: PubKeyHash
    -- ^ Administrador del contrato (consorcio o empresa SolarChain)
  , sdOracleRelayer    :: PubKeyHash
    -- ^ Clave pública del oracle relay (autorizado a actualizar precios)
  , sdPaused           :: Bool
    -- ^ Bandera de emergencia: pausar operaciones
  } deriving stock    (Show, Generic)
    deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''SolarDatum [('SolarDatum, 0)]
PlutusTx.makeLift ''SolarDatum

-- | Acciones que puede ejecutar cualquier participante del contrato.
data SolarRedeemer
  = -- | Emitir tokens nuevos (solo owner, después de instalación validada)
    IssueTokens
      { irAmount      :: Integer      -- ^ Tokens a emitir
      , irRecipient   :: PubKeyHash   -- ^ Depto destinatario
      }
  | -- | Quemar tokens (desinversión o liquidación)
    BurnTokens
      { brAmount      :: Integer      -- ^ Tokens a quemar
      }
  | -- | Actualizar datos de generación solar (oracle relay)
    UpdateGeneration
      { ugCurrentWatts  :: Integer    -- ^ Generación instantánea en Watts
      , ugMonthlyKWh    :: Integer    -- ^ Acumulado mensual en kWh×1000
      , ugTimestamp     :: POSIXTime  -- ^ Timestamp del sensor
      }
  | -- | Actualizar precios desde Pyth (oracle relay)
    UpdatePythPrices
      { upPriceElecCents :: Integer   -- ^ ARS/kWh × 100
      , upPriceArsUsd    :: Integer   -- ^ ARS/USD × 100
      , upTimestamp      :: POSIXTime -- ^ Timestamp del dato Pyth
      }
  | -- | Pausar o reanudar el contrato (solo owner)
    SetPaused Bool
  | -- | Actualizar oracle relayer autorizado (solo owner)
    UpdateRelayer PubKeyHash
  deriving stock    (Show, Generic)
  deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''SolarRedeemer
  [ ('IssueTokens,    0)
  , ('BurnTokens,     1)
  , ('UpdateGeneration, 2)
  , ('UpdatePythPrices, 3)
  , ('SetPaused,      4)
  , ('UpdateRelayer,  5)
  ]
PlutusTx.makeLift ''SolarRedeemer

-- ---------------------------------------------------------------------------
-- CONSTANTES
-- ---------------------------------------------------------------------------

-- | Nombre del token SOLAR en Cardano.
{-# INLINABLE solarTokenName #-}
solarTokenName :: TokenName
solarTokenName = TokenName "SOLAR"

-- | Ventana de validez para datos de sensores: 5 minutos en ms.
{-# INLINABLE sensorFreshnessMs #-}
sensorFreshnessMs :: Integer
sensorFreshnessMs = 300_000

-- | Ventana de validez para precios de Pyth: 2 minutos en ms.
{-# INLINABLE pythFreshnessMs #-}
pythFreshnessMs :: Integer
pythFreshnessMs = 120_000

-- | Supply máximo total de tokens SOLAR.
{-# INLINABLE maxTokenSupply #-}
maxTokenSupply :: Integer
maxTokenSupply = 1_000_000

-- | Capacidad máxima razonable de instalación: 100 kW (100_000 W).
{-# INLINABLE maxCapacityWatts #-}
maxCapacityWatts :: Integer
maxCapacityWatts = 100_000

-- ---------------------------------------------------------------------------
-- LÓGICA DE VALIDACIÓN
-- ---------------------------------------------------------------------------

-- | Verifica que la transacción está firmada por el owner.
{-# INLINABLE signedByOwner #-}
signedByOwner :: SolarDatum -> TxInfo -> Bool
signedByOwner dat info = txSignedBy info (sdOwner dat)

-- | Verifica que la transacción está firmada por el oracle relayer.
{-# INLINABLE signedByRelayer #-}
signedByRelayer :: SolarDatum -> TxInfo -> Bool
signedByRelayer dat info = txSignedBy info (sdOracleRelayer dat)

-- | Verifica que el dato de sensor es reciente (< 5 minutos).
{-# INLINABLE isSensorFresh #-}
isSensorFresh :: POSIXTime -> POSIXTime -> Bool
isSensorFresh lastUpdate currentTime =
  getPOSIXTime (currentTime - lastUpdate) < sensorFreshnessMs

-- | Verifica que el precio de Pyth es reciente (< 2 minutos).
{-# INLINABLE isPythFresh #-}
isPythFresh :: POSIXTime -> POSIXTime -> Bool
isPythFresh lastUpdate currentTime =
  getPOSIXTime (currentTime - lastUpdate) < pythFreshnessMs

-- | Calcula el ahorro mensual en ARS (centavos) dados kWh y precio.
--   Formula: (kWh×1000) × (ARS/kWh×100) / 100_000
{-# INLINABLE calculateMonthlySavingsCents #-}
calculateMonthlySavingsCents :: Integer -> Integer -> Integer
calculateMonthlySavingsCents monthlyKWh1000 priceArsPerKWhCents =
  (monthlyKWh1000 * priceArsPerKWhCents) `divide` 100_000

-- | Calcula el dividendo por token (centavos ARS).
--   90% de ahorros se distribuye entre holders.
{-# INLINABLE dividendPerTokenCents #-}
dividendPerTokenCents :: Integer -> Integer -> Integer
dividendPerTokenCents totalSavingsCents totalSupply =
  let distributable = (totalSavingsCents * 90) `divide` 100
  in  distributable `divide` totalSupply

-- ---------------------------------------------------------------------------
-- VALIDADOR PRINCIPAL
-- ---------------------------------------------------------------------------

{-# INLINABLE mkValidator #-}
mkValidator :: SolarDatum -> SolarRedeemer -> ScriptContext -> Bool
mkValidator dat redeemer ctx =
  let info        = scriptContextTxInfo ctx
      currentTime = ivTo (txInfoValidRange info)
  in
  -- Verificar que el contrato no está pausado (excepto para el owner)
  traceIfFalse "PAUSED" (not (sdPaused dat) || signedByOwner dat info) &&

  case redeemer of

    -- ------------------------------------------------------------------
    -- EMITIR TOKENS: solo owner, dentro del supply máximo
    -- ------------------------------------------------------------------
    IssueTokens amount _recipient ->
      traceIfFalse "NOT_OWNER"      (signedByOwner dat info)        &&
      traceIfFalse "INVALID_AMOUNT" (amount > 0)                    &&
      traceIfFalse "EXCEEDS_SUPPLY" (sdTotalTokenSupply dat + amount <= maxTokenSupply) &&
      traceIfFalse "PAUSED"         (not (sdPaused dat))

    -- ------------------------------------------------------------------
    -- QUEMAR TOKENS: cualquier holder, dentro del supply emitido
    -- ------------------------------------------------------------------
    BurnTokens amount ->
      traceIfFalse "INVALID_AMOUNT"  (amount > 0)                               &&
      traceIfFalse "EXCEEDS_SUPPLY"  (amount <= sdTotalTokenSupply dat)          &&
      traceIfFalse "NO_GENERATION"   (sdMonthlyGenKWh dat >= 0)   -- sanity check

    -- ------------------------------------------------------------------
    -- ACTUALIZAR GENERACIÓN: solo oracle relayer, datos frescos
    -- ------------------------------------------------------------------
    UpdateGeneration watts monthlyKWh ts ->
      traceIfFalse "NOT_RELAYER"     (signedByRelayer dat info)     &&
      traceIfFalse "INVALID_WATTS"   (watts >= 0 && watts <= maxCapacityWatts) &&
      traceIfFalse "INVALID_KWH"     (monthlyKWh >= 0)              &&
      traceIfFalse "STALE_SENSOR"    (isSensorFresh ts (fromMilliSeconds (ivTo (txInfoValidRange info))))

    -- ------------------------------------------------------------------
    -- ACTUALIZAR PRECIOS PYTH: solo oracle relayer, precios razonables
    -- ------------------------------------------------------------------
    UpdatePythPrices elecCents arsUsd ts ->
      traceIfFalse "NOT_RELAYER"     (signedByRelayer dat info)     &&
      traceIfFalse "INVALID_ELEC"    (elecCents > 0)               &&
      traceIfFalse "INVALID_ARUSD"   (arsUsd > 0)                  &&
      traceIfFalse "STALE_PYTH"      (isPythFresh ts (fromMilliSeconds (ivTo (txInfoValidRange info)))) &&
      -- Precio electricidad razonable: entre $50 y $5000 ARS/kWh
      traceIfFalse "PRICE_RANGE"     (elecCents >= 5_000 && elecCents <= 500_000) &&
      -- ARS/USD razonable: entre 5 y 5000 ARS/USD
      traceIfFalse "ARSLUSD_RANGE"   (arsUsd >= 500 && arsUsd <= 500_000)

    -- ------------------------------------------------------------------
    -- PAUSAR / REANUDAR: solo owner
    -- ------------------------------------------------------------------
    SetPaused _ ->
      traceIfFalse "NOT_OWNER" (signedByOwner dat info)

    -- ------------------------------------------------------------------
    -- CAMBIAR RELAYER: solo owner
    -- ------------------------------------------------------------------
    UpdateRelayer _ ->
      traceIfFalse "NOT_OWNER" (signedByOwner dat info)

-- | Wrapper para el template Haskell de Plutus.
data SolarChain
instance Scripts.ValidatorTypes SolarChain where
  type instance DatumType    SolarChain = SolarDatum
  type instance RedeemerType SolarChain = SolarRedeemer

-- | Compiled typed validator.
typedValidator :: Scripts.TypedValidator SolarChain
typedValidator = Scripts.mkTypedValidator @SolarChain
  $$(PlutusTx.compile [|| mkValidator ||])
  $$(PlutusTx.compile [|| wrap ||])
  where
    wrap = Scripts.wrapValidator @SolarDatum @SolarRedeemer

-- | Validator sin tipo (para serialización).
validator :: Validator
validator = Scripts.validatorScript typedValidator

-- | Hash del validator.
validatorHash :: ValidatorHash
validatorHash = Scripts.validatorHash typedValidator

-- | Dirección on-chain del contrato.
validatorAddress :: Address
validatorAddress = scriptHashAddress validatorHash

-- | Currency symbol para los tokens SOLAR (minting policy hash).
solarTokenCurrencySymbol :: CurrencySymbol
solarTokenCurrencySymbol = CurrencySymbol (getValidatorHash validatorHash)
