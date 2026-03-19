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

-- | DividendDistributor: Distribución automática de dividendos.
--
--   Este contrato acumula los ahorros mensuales del edificio y,
--   al cierre de cada período, distribuye los dividendos
--   proporcionales a cada token holder, completamente on-chain
--   y sin intermediarios.
--
--   El ciclo de vida es:
--     1. Oracle relay actualiza EnergyOracle con precios Pyth
--     2. Oracle relay registra la generación mensual (kWh)
--     3. Al día 30, owner dispara ClosePeriod
--     4. Contrato calcula dividendo por token y marca el batch
--     5. Cada holder hace claim de su dividendo
--
--   Buildathon Cardano + Pyth Network — Buenos Aires, Marzo 2026.

module DividendDistributor
  ( DistributorDatum (..)
  , DistributorRedeemer (..)
  , DividendBatch (..)
  , HolderClaim (..)
  , BatchStatus (..)
  , typedDistributorValidator
  , distributorValidator
  , distributorHash
  , distributorAddress
  -- * Pure helpers (testeables fuera de Plutus)
  , dividendForHolder
  , netSavings
  , batchIsClaimable
  ) where

import           Data.Aeson           (FromJSON, ToJSON)
import           GHC.Generics         (Generic)
import           Ledger               hiding (singleton)
import qualified Ledger.Typed.Scripts as Scripts
import qualified PlutusTx
import           PlutusTx.Prelude     hiding (Semigroup (..), unless)
import           Prelude              (Show)

import           EnergyOracle         (FeedState (..), calculateSavingsARS,
                                       validateFeed)

-- ---------------------------------------------------------------------------
-- TIPOS
-- ---------------------------------------------------------------------------

-- | Estado de un batch de dividendos.
data BatchStatus
  = BatchOpen      -- ^ Período en curso, acumulando generación
  | BatchPending   -- ^ Período cerrado, listo para distribución
  | BatchPaid      -- ^ Todos los dividendos cobrados
  deriving stock    (Show, Generic, Eq, Ord)
  deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''BatchStatus
  [ ('BatchOpen,    0)
  , ('BatchPending, 1)
  , ('BatchPaid,    2)
  ]
PlutusTx.makeLift ''BatchStatus

-- | Un batch mensual de dividendos.
data DividendBatch = DividendBatch
  { dbBatchId          :: Integer
    -- ^ ID secuencial (ej: 202603 = marzo 2026)
  , dbPeriodStartMs    :: POSIXTime
    -- ^ Inicio del período
  , dbPeriodEndMs      :: POSIXTime
    -- ^ Fin del período (cuando se cierra)
  , dbTotalGenKWh1000  :: Integer
    -- ^ Generación total del período en kWh×1000
  , dbElecPriceCents   :: Integer
    -- ^ Precio electricidad ARS/kWh × 100 (de Pyth al cierre)
  , dbArsUsdCents      :: Integer
    -- ^ ARS/USD × 100 (de Pyth al cierre)
  , dbGrossSavingsCents :: Integer
    -- ^ Ahorros brutos = kWh × precio (en centavos ARS)
  , dbNetSavingsCents  :: Integer
    -- ^ Ahorros netos = 90% de brutos (10% va a fees/mantenimiento)
  , dbDivPerTokenCents :: Integer
    -- ^ Dividendo por token (centavos ARS)
  , dbTotalTokenSupply :: Integer
    -- ^ Supply total de tokens en este período
  , dbPythValidated    :: Bool
    -- ^ ¿Los datos de Pyth pasaron validación?
  , dbStatus           :: BatchStatus
    -- ^ Estado del batch
  , dbClaimedCount     :: Integer
    -- ^ Cuántos holders ya cobraron
  } deriving stock    (Show, Generic)
    deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''DividendBatch [('DividendBatch, 0)]
PlutusTx.makeLift ''DividendBatch

-- | Registro de claim por holder.
data HolderClaim = HolderClaim
  { hcHolder       :: PubKeyHash
  , hcTokenAmount  :: Integer  -- ^ Tokens que posee
  , hcBatchId      :: Integer  -- ^ Batch del que cobra
  , hcClaimedMs    :: POSIXTime
  } deriving stock    (Show, Generic)
    deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''HolderClaim [('HolderClaim, 0)]
PlutusTx.makeLift ''HolderClaim

-- | Estado completo del distribuidor.
data DistributorDatum = DistributorDatum
  { ddBuildingId       :: BuiltinByteString
    -- ^ Referencia al edificio (mismo que SolarChainToken)
  , ddCurrentBatch     :: DividendBatch
    -- ^ Batch activo (período actual)
  , ddHistoryCount     :: Integer
    -- ^ Cuántos batches históricos hay (para indexar off-chain)
  , ddTotalDistributed :: Integer
    -- ^ Acumulado histórico de dividendos distribuidos (centavos ARS)
  , ddOwner            :: PubKeyHash
    -- ^ Owner (puede cerrar períodos y actualizar parámetros)
  , ddOracleRelayer    :: PubKeyHash
    -- ^ Relayer autorizado a actualizar generación
  , ddFeeRecipient     :: PubKeyHash
    -- ^ Destinatario del 10% de fee (mantenimiento, SolarChain fee)
  , ddMinClaimCents    :: Integer
    -- ^ Mínimo de dividendo para poder hacer claim (anti-dust)
  } deriving stock    (Show, Generic)
    deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''DistributorDatum [('DistributorDatum, 0)]
PlutusTx.makeLift ''DistributorDatum

-- | Acciones del distribuidor.
data DistributorRedeemer
  = -- | Actualizar kWh generados (oracle relay, mid-period)
    RecordGeneration
      { rgKWh1000   :: Integer    -- ^ kWh acumulados × 1000
      , rgTimestamp :: POSIXTime  -- ^ Timestamp sensor
      }
  | -- | Cerrar el período y calcular dividendos (owner)
    ClosePeriod
      { cpElecFeed :: FeedState   -- ^ Feed electricidad de Pyth al cierre
      , cpArsUsd   :: FeedState   -- ^ Feed ARS/USD de Pyth al cierre
      }
  | -- | Holder cobra su dividendo del batch actual
    ClaimDividend
      { cdHolder      :: PubKeyHash
      , cdTokenAmount :: Integer   -- ^ Tokens que tiene el holder
      , cdBatchId     :: Integer   -- ^ Batch que quiere cobrar
      }
  | -- | Abrir nuevo período (owner, después de que el anterior está Paid)
    OpenNewPeriod Integer
    -- ^ Nuevo batch ID
  deriving stock    (Show, Generic)
  deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''DistributorRedeemer
  [ ('RecordGeneration, 0)
  , ('ClosePeriod,      1)
  , ('ClaimDividend,    2)
  , ('OpenNewPeriod,    3)
  ]
PlutusTx.makeLift ''DistributorRedeemer

-- ---------------------------------------------------------------------------
-- CONSTANTES
-- ---------------------------------------------------------------------------

-- | Porcentaje de ahorros que va a los holders (en %, sobre 100).
{-# INLINABLE holderSharePct #-}
holderSharePct :: Integer
holderSharePct = 90

-- | Máxima antigüedad aceptable de feeds Pyth al cierre del período: 5 min.
{-# INLINABLE closePeriodMaxFeedAgeMs #-}
closePeriodMaxFeedAgeMs :: Integer
closePeriodMaxFeedAgeMs = 300_000

-- | Max PPM de confianza aceptable al cierre.
{-# INLINABLE closePeriodMaxPPM #-}
closePeriodMaxPPM :: Integer
closePeriodMaxPPM = 15_000   -- 1.5%

-- ---------------------------------------------------------------------------
-- FUNCIONES PURAS (exportadas y testeables)
-- ---------------------------------------------------------------------------

-- | Calcula los ahorros netos (después de fee del 10%).
{-# INLINABLE netSavings #-}
netSavings :: Integer  -- ^ Ahorros brutos en centavos
           -> Integer  -- ^ Ahorros netos en centavos
netSavings gross = (gross * holderSharePct) `divide` 100

-- | Calcula el dividendo para un holder específico.
{-# INLINABLE dividendForHolder #-}
dividendForHolder :: DividendBatch
                  -> Integer   -- ^ Tokens del holder
                  -> Integer   -- ^ Dividendo en centavos ARS
dividendForHolder batch holderTokens =
  if dbTotalTokenSupply batch == 0
    then 0
    else (dbNetSavingsCents batch * holderTokens)
           `divide` dbTotalTokenSupply batch

-- | Verifica si un batch está listo para que los holders hagan claim.
{-# INLINABLE batchIsClaimable #-}
batchIsClaimable :: DividendBatch -> Bool
batchIsClaimable batch =
  dbStatus batch == BatchPending &&
  dbPythValidated batch          &&
  dbNetSavingsCents batch > 0

-- | Construye el DividendBatch con los cálculos al cerrar el período.
{-# INLINABLE buildClosedBatch #-}
buildClosedBatch :: DividendBatch
                 -> FeedState   -- ^ Feed electricidad
                 -> FeedState   -- ^ Feed ARS/USD
                 -> POSIXTime   -- ^ Tiempo de cierre
                 -> DividendBatch
buildClosedBatch openBatch elecFeed arsUsdFeed closeTime =
  let gross = calculateSavingsARS (dbTotalGenKWh1000 openBatch) elecFeed
      net   = netSavings gross
      dpt   = if dbTotalTokenSupply openBatch > 0
                then net `divide` dbTotalTokenSupply openBatch
                else 0
  in openBatch
       { dbPeriodEndMs       = closeTime
       , dbElecPriceCents    = fsPriceCents elecFeed
       , dbArsUsdCents       = fsPriceCents arsUsdFeed
       , dbGrossSavingsCents = gross
       , dbNetSavingsCents   = net
       , dbDivPerTokenCents  = dpt
       , dbPythValidated     = True
       , dbStatus            = BatchPending
       }

-- ---------------------------------------------------------------------------
-- VALIDADOR
-- ---------------------------------------------------------------------------

{-# INLINABLE mkDistributorValidator #-}
mkDistributorValidator :: DistributorDatum
                       -> DistributorRedeemer
                       -> ScriptContext
                       -> Bool
mkDistributorValidator dat redeemer ctx =
  let info        = scriptContextTxInfo ctx
      currentTime = fromMilliSeconds $ ivTo (txInfoValidRange info)
      batch       = ddCurrentBatch dat
      isOwner     = txSignedBy info (ddOwner dat)
      isRelayer   = txSignedBy info (ddOracleRelayer dat)
  in
  case redeemer of

    -- ----------------------------------------------------------------
    -- REGISTRAR GENERACIÓN: oracle relay, período abierto
    -- ----------------------------------------------------------------
    RecordGeneration kWh1000 _ts ->
      traceIfFalse "NOT_RELAYER"   isRelayer &&
      traceIfFalse "BATCH_CLOSED"  (dbStatus batch == BatchOpen)  &&
      traceIfFalse "INVALID_KWH"   (kWh1000 >= 0)                &&
      -- kWh debe ser >= al acumulado anterior (solo suma, no resta)
      traceIfFalse "KWH_DECREASED" (kWh1000 >= dbTotalGenKWh1000 batch)

    -- ----------------------------------------------------------------
    -- CERRAR PERÍODO: owner, con feeds Pyth frescos
    -- ----------------------------------------------------------------
    ClosePeriod elecFeed arsUsdFeed ->
      traceIfFalse "NOT_OWNER"       isOwner                       &&
      traceIfFalse "BATCH_NOT_OPEN"  (dbStatus batch == BatchOpen) &&
      traceIfFalse "NO_GENERATION"   (dbTotalGenKWh1000 batch > 0) &&
      -- Validar feed de electricidad
      traceIfFalse "BAD_ELEC_FEED"
        (validateFeed elecFeed currentTime
           closePeriodMaxFeedAgeMs closePeriodMaxPPM)              &&
      -- Validar feed ARS/USD
      traceIfFalse "BAD_ARSUSD_FEED"
        (validateFeed arsUsdFeed currentTime
           closePeriodMaxFeedAgeMs closePeriodMaxPPM)              &&
      -- Los ahorros calculados deben ser positivos
      traceIfFalse "ZERO_SAVINGS"
        (calculateSavingsARS (dbTotalGenKWh1000 batch) elecFeed > 0)

    -- ----------------------------------------------------------------
    -- CLAIM DIVIDENDO: cualquier holder, batch en Pending
    -- ----------------------------------------------------------------
    ClaimDividend holder tokenAmount batchId ->
      traceIfFalse "WRONG_BATCH"     (batchId == dbBatchId batch)       &&
      traceIfFalse "NOT_CLAIMABLE"   (batchIsClaimable batch)           &&
      traceIfFalse "INVALID_TOKENS"  (tokenAmount > 0)                  &&
      traceIfFalse "HOLDER_SIGNED"   (txSignedBy info holder)           &&
      -- Verificar que el dividendo supera el mínimo anti-dust
      traceIfFalse "BELOW_MINIMUM"
        (dividendForHolder batch tokenAmount >= ddMinClaimCents dat)

    -- ----------------------------------------------------------------
    -- ABRIR NUEVO PERÍODO: owner, batch anterior en Paid
    -- ----------------------------------------------------------------
    OpenNewPeriod newBatchId ->
      traceIfFalse "NOT_OWNER"       isOwner                          &&
      traceIfFalse "PREV_NOT_PAID"   (dbStatus batch == BatchPaid)    &&
      traceIfFalse "INVALID_BATCHID" (newBatchId > dbBatchId batch)

-- | Wrapper Plutus.
data DistributorTypes
instance Scripts.ValidatorTypes DistributorTypes where
  type instance DatumType    DistributorTypes = DistributorDatum
  type instance RedeemerType DistributorTypes = DistributorRedeemer

typedDistributorValidator :: Scripts.TypedValidator DistributorTypes
typedDistributorValidator = Scripts.mkTypedValidator @DistributorTypes
  $$(PlutusTx.compile [|| mkDistributorValidator ||])
  $$(PlutusTx.compile [|| wrap ||])
  where
    wrap = Scripts.wrapValidator @DistributorDatum @DistributorRedeemer

distributorValidator :: Validator
distributorValidator = Scripts.validatorScript typedDistributorValidator

distributorHash :: ValidatorHash
distributorHash = Scripts.validatorHash typedDistributorValidator

distributorAddress :: Address
distributorAddress = scriptHashAddress distributorHash
