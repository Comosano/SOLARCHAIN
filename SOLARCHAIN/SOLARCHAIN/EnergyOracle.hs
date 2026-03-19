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

-- | EnergyOracle: Contrato de integración con Pyth Network.
--
--   Este contrato actúa como el "portero" de datos externos:
--   solo acepta actualizaciones de precios que cumplan los criterios
--   de frescura y confianza de Pyth, y los publica on-chain para
--   que el resto de contratos los consuman.
--
--   Flujo:
--     Pyth Network → Oracle Relay (off-chain) → EnergyOracle.hs (on-chain)
--       → SolarChainToken.hs / DividendDistributor.hs
--
--   Buildathon Cardano + Pyth Network — Buenos Aires, Marzo 2026.

module EnergyOracle
  ( OracleDatum (..)
  , OracleRedeemer (..)
  , PythFeedId (..)
  , FeedState (..)
  , typedOracleValidator
  , oracleValidator
  , oracleValidatorHash
  , oracleAddress
  -- * Helpers exportados (usados por DividendDistributor)
  , isDataFresh
  , isConfidenceAcceptable
  , validateFeed
  , calculateSavingsARS
  , applyInflationAdjustment
  ) where

import           Data.Aeson           (FromJSON, ToJSON)
import           GHC.Generics         (Generic)
import           Ledger               hiding (singleton)
import qualified Ledger.Typed.Scripts as Scripts
import qualified PlutusTx
import           PlutusTx.Prelude     hiding (Semigroup (..), unless)
import           Prelude              (Show)

-- ---------------------------------------------------------------------------
-- TIPOS: FEEDS DE PYTH
-- ---------------------------------------------------------------------------

-- | Identificador de feed de Pyth que usamos.
data PythFeedId
  = FeedArsUsd        -- ^ Tipo de cambio ARS/USD
  | FeedElecArs       -- ^ Precio electricidad ARS/kWh (mercado spot CABA)
  | FeedInflacionArs  -- ^ Índice de inflación ARS anual (INDEC)
  deriving stock    (Show, Generic, Eq, Ord)
  deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''PythFeedId
  [ ('FeedArsUsd,       0)
  , ('FeedElecArs,      1)
  , ('FeedInflacionArs, 2)
  ]
PlutusTx.makeLift ''PythFeedId

-- | Estado de un feed individual publicado en el contrato.
data FeedState = FeedState
  { fsId               :: PythFeedId
    -- ^ Qué feed es
  , fsPriceCents       :: Integer
    -- ^ Precio en centavos (× 100) para evitar decimales
    --   ARS/USD: 2250 = $22.50 | Elec: 30000 = $300 ARS/kWh
  , fsConfidencePPM    :: Integer
    -- ^ Nivel de confianza en partes por millón (PPM)
    --   < 10000 PPM = < 1% incertidumbre = ACEPTABLE
    --   > 50000 PPM = > 5% incertidumbre = RECHAZADO
  , fsPublishTimeMs    :: POSIXTime
    -- ^ Timestamp de publicación en Pyth (ms POSIX)
  , fsOnChainTimeMs    :: POSIXTime
    -- ^ Timestamp de cuando se subió a Cardano
  , fsExponent         :: Integer
    -- ^ Exponente de precio (Pyth usa exponent negativo)
    --   Ejemplo: price=30000, exponent=-2 → real=300.00
  } deriving stock    (Show, Generic)
    deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''FeedState [('FeedState, 0)]
PlutusTx.makeLift ''FeedState

-- ---------------------------------------------------------------------------
-- DATUM Y REDEEMER DEL ORACLE
-- ---------------------------------------------------------------------------

-- | Estado completo del oracle on-chain.
data OracleDatum = OracleDatum
  { odFeedArsUsd        :: FeedState
    -- ^ Último precio ARS/USD validado
  , odFeedElecArs       :: FeedState
    -- ^ Último precio electricidad ARS/kWh validado
  , odFeedInflacion     :: FeedState
    -- ^ Último índice de inflación validado
  , odAuthorizedRelayer :: PubKeyHash
    -- ^ Única clave autorizada para actualizar feeds
  , odOwner             :: PubKeyHash
    -- ^ Owner que puede cambiar el relayer o pausar
  , odUpdateCount       :: Integer
    -- ^ Contador de actualizaciones (para auditoría)
  , odIsPaused          :: Bool
    -- ^ Oracle en pausa (emergencia)
  } deriving stock    (Show, Generic)
    deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''OracleDatum [('OracleDatum, 0)]
PlutusTx.makeLift ''OracleDatum

-- | Acciones del oracle.
data OracleRedeemer
  = -- | Actualizar uno o más feeds (solo relayer)
    UpdateFeeds
      { ufArsUsd   :: Maybe FeedState  -- ^ Nuevo dato ARS/USD (si hay)
      , ufElecArs  :: Maybe FeedState  -- ^ Nuevo dato electricidad (si hay)
      , ufInflac   :: Maybe FeedState  -- ^ Nuevo dato inflación (si hay)
      }
  | -- | Cambiar relayer autorizado (solo owner)
    ChangeRelayer PubKeyHash
  | -- | Pausar o reanudar (solo owner)
    PauseOracle Bool
  deriving stock    (Show, Generic)
  deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''OracleRedeemer
  [ ('UpdateFeeds,    0)
  , ('ChangeRelayer,  1)
  , ('PauseOracle,    2)
  ]
PlutusTx.makeLift ''OracleRedeemer

-- ---------------------------------------------------------------------------
-- CONSTANTES
-- ---------------------------------------------------------------------------

-- | Máxima antigüedad de un dato de Pyth: 2 minutos (120_000 ms).
{-# INLINABLE maxFeedAgeMsElec #-}
maxFeedAgeMsElec :: Integer
maxFeedAgeMsElec = 120_000

-- | Para inflación (actualización semanal), toleramos 8 días.
{-# INLINABLE maxFeedAgeMsInflacion #-}
maxFeedAgeMsInflacion :: Integer
maxFeedAgeMsInflacion = 691_200_000

-- | Confianza máxima aceptable en PPM.
--   < 10000 PPM ≈ < 1% → BUENO
--   < 50000 PPM ≈ < 5% → ACEPTABLE para inflación
{-# INLINABLE maxConfidencePPM #-}
maxConfidencePPM :: Integer
maxConfidencePPM = 10_000

{-# INLINABLE maxConfidencePPMInflacion #-}
maxConfidencePPMInflacion :: Integer
maxConfidencePPMInflacion = 50_000

-- ---------------------------------------------------------------------------
-- FUNCIONES DE VALIDACIÓN (exportadas y usadas por otros contratos)
-- ---------------------------------------------------------------------------

-- | Verifica que un feed no es demasiado antiguo.
{-# INLINABLE isDataFresh #-}
isDataFresh :: FeedState  -- ^ Feed a verificar
            -> POSIXTime  -- ^ Tiempo actual del bloque
            -> Integer    -- ^ Max antigüedad en ms
            -> Bool
isDataFresh feed currentTime maxAgeMs =
  let ageMs = getPOSIXTime (currentTime - fsPublishTimeMs feed)
  in  ageMs >= 0 && ageMs <= maxAgeMs

-- | Verifica que la confianza de Pyth es aceptable.
{-# INLINABLE isConfidenceAcceptable #-}
isConfidenceAcceptable :: FeedState -> Integer -> Bool
isConfidenceAcceptable feed maxPPM =
  fsConfidencePPM feed >= 0 && fsConfidencePPM feed <= maxPPM

-- | Precio positivo y en rango plausible.
{-# INLINABLE isPricePositive #-}
isPricePositive :: FeedState -> Bool
isPricePositive feed = fsPriceCents feed > 0

-- | Validación completa de un feed (frescura + confianza + precio válido).
{-# INLINABLE validateFeed #-}
validateFeed :: FeedState
             -> POSIXTime  -- ^ Tiempo actual
             -> Integer    -- ^ Max antigüedad permitida en ms
             -> Integer    -- ^ Max PPM permitida
             -> Bool
validateFeed feed currentTime maxAge maxPPM =
  isPricePositive feed             &&
  isDataFresh feed currentTime maxAge &&
  isConfidenceAcceptable feed maxPPM

-- | Calcula ahorros mensuales totales en ARS (centavos).
--   Parámetros: kWh generados × 1000, feed de electricidad.
{-# INLINABLE calculateSavingsARS #-}
calculateSavingsARS :: Integer    -- ^ kWh mensuales × 1000
                    -> FeedState  -- ^ Feed de precio electricidad
                    -> Integer    -- ^ Ahorros en ARS × 100 (centavos)
calculateSavingsARS monthlyKWh1000 elecFeed =
  -- (kWh×1000) × (ARS/kWh×100) / 100_000 = ARS×100
  (monthlyKWh1000 * fsPriceCents elecFeed) `divide` 100_000

-- | Ajusta un monto por inflación anual.
--   Usado para proyectar el valor futuro de los tokens.
{-# INLINABLE applyInflationAdjustment #-}
applyInflationAdjustment :: Integer    -- ^ Monto original en centavos
                         -> FeedState  -- ^ Feed de inflación (% × 100)
                         -> Integer    -- ^ Meses a proyectar
                         -> Integer    -- ^ Monto ajustado
applyInflationAdjustment amount inflacFeed months =
  let annualRatePct = fsPriceCents inflacFeed `divide` 100
      -- Aproximación lineal mensual: amount × (1 + rate/12)^months
      -- Para simplificar on-chain, usamos (1 + rate×months/1200)
      factor = 1000 + (annualRatePct * months * 1000) `divide` 1200
  in  (amount * factor) `divide` 1000

-- ---------------------------------------------------------------------------
-- VALIDADOR DEL ORACLE
-- ---------------------------------------------------------------------------

{-# INLINABLE mkOracleValidator #-}
mkOracleValidator :: OracleDatum -> OracleRedeemer -> ScriptContext -> Bool
mkOracleValidator dat redeemer ctx =
  let info        = scriptContextTxInfo ctx
      currentTime = fromMilliSeconds $ ivTo (txInfoValidRange info)
      isRelayer   = txSignedBy info (odAuthorizedRelayer dat)
      isOwner     = txSignedBy info (odOwner dat)
  in
  -- Contrato no pausado (excepto owner puede despausarlo)
  traceIfFalse "ORACLE_PAUSED"  (not (odIsPaused dat) || isOwner) &&

  case redeemer of

    -- ----------------------------------------------------------------
    -- ACTUALIZAR FEEDS: solo relayer, cada feed validado individualmente
    -- ----------------------------------------------------------------
    UpdateFeeds mArsUsd mElecArs mInflac ->
      traceIfFalse "NOT_RELAYER" isRelayer &&

      -- Si vienen datos ARS/USD: validar frescura y confianza
      traceIfFalse "BAD_ARSUSD" (case mArsUsd of
        Nothing   -> True
        Just feed -> validateFeed feed currentTime maxFeedAgeMsElec maxConfidencePPM &&
                     -- Rango razonable: 5–5000 ARS/USD
                     fsPriceCents feed >= 500 && fsPriceCents feed <= 500_000
      ) &&

      -- Si vienen datos electricidad: validar
      traceIfFalse "BAD_ELEC" (case mElecArs of
        Nothing   -> True
        Just feed -> validateFeed feed currentTime maxFeedAgeMsElec maxConfidencePPM &&
                     -- Rango razonable: $50–$5000 ARS/kWh
                     fsPriceCents feed >= 5_000 && fsPriceCents feed <= 500_000
      ) &&

      -- Si vienen datos inflación: validar (tolerancia mayor en frescura y PPM)
      traceIfFalse "BAD_INFLAC" (case mInflac of
        Nothing   -> True
        Just feed -> validateFeed feed currentTime maxFeedAgeMsInflacion maxConfidencePPMInflacion &&
                     -- Inflación anual entre 0% y 10000%
                     fsPriceCents feed >= 0 && fsPriceCents feed <= 1_000_000
      )

    -- ----------------------------------------------------------------
    -- CAMBIAR RELAYER: solo owner
    -- ----------------------------------------------------------------
    ChangeRelayer _ ->
      traceIfFalse "NOT_OWNER" isOwner

    -- ----------------------------------------------------------------
    -- PAUSAR / REANUDAR: solo owner
    -- ----------------------------------------------------------------
    PauseOracle _ ->
      traceIfFalse "NOT_OWNER" isOwner

-- | Wrapper estándar Plutus.
data EnergyOracleTypes
instance Scripts.ValidatorTypes EnergyOracleTypes where
  type instance DatumType    EnergyOracleTypes = OracleDatum
  type instance RedeemerType EnergyOracleTypes = OracleRedeemer

typedOracleValidator :: Scripts.TypedValidator EnergyOracleTypes
typedOracleValidator = Scripts.mkTypedValidator @EnergyOracleTypes
  $$(PlutusTx.compile [|| mkOracleValidator ||])
  $$(PlutusTx.compile [|| wrap ||])
  where
    wrap = Scripts.wrapValidator @OracleDatum @OracleRedeemer

oracleValidator :: Validator
oracleValidator = Scripts.validatorScript typedOracleValidator

oracleValidatorHash :: ValidatorHash
oracleValidatorHash = Scripts.validatorHash typedOracleValidator

oracleAddress :: Address
oracleAddress = scriptHashAddress oracleValidatorHash
