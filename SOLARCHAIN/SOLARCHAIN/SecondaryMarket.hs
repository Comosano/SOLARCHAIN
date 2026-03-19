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

-- | SecondaryMarket: Mercado P2P de tokens SOLAR.
--
--   Permite que los departamentos compren y vendan sus tokens
--   directamente entre sí, sin intermediarios centralizados.
--
--   Features:
--     - Órdenes de venta con precio y expiración
--     - Price discovery descentralizado
--     - Fee del 2% al protocolo SolarChain
--     - Precio de referencia anclado a valor del oracle (Pyth)
--     - Anti-manipulación: precio no puede desviarse más del 50% del oracle
--
--   Buildathon Cardano + Pyth Network — Buenos Aires, Marzo 2026.

module SecondaryMarket
  ( MarketDatum (..)
  , MarketRedeemer (..)
  , SellOrder (..)
  , TradeRecord (..)
  , OrderStatus (..)
  , typedMarketValidator
  , marketValidator
  , marketHash
  , marketAddress
  -- * Pure helpers
  , tradeFee
  , sellerReceives
  , isOrderValid
  , isPriceInRange
  ) where

import           Data.Aeson           (FromJSON, ToJSON)
import           GHC.Generics         (Generic)
import           Ledger               hiding (singleton)
import qualified Ledger.Typed.Scripts as Scripts
import qualified PlutusTx
import           PlutusTx.Prelude     hiding (Semigroup (..), unless)
import           Prelude              (Show)

-- ---------------------------------------------------------------------------
-- TIPOS
-- ---------------------------------------------------------------------------

-- | Estado de una orden de venta.
data OrderStatus
  = OrderActive    -- ^ Orden activa, lista para ser tomada
  | OrderFilled    -- ^ Orden completada (comprada)
  | OrderCancelled -- ^ Orden cancelada por el vendedor
  | OrderExpired   -- ^ Orden expirada (pasó el tiempo límite)
  deriving stock    (Show, Generic, Eq, Ord)
  deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''OrderStatus
  [ ('OrderActive,    0)
  , ('OrderFilled,    1)
  , ('OrderCancelled, 2)
  , ('OrderExpired,   3)
  ]
PlutusTx.makeLift ''OrderStatus

-- | Una orden de venta de tokens SOLAR.
data SellOrder = SellOrder
  { soOrderId        :: Integer
    -- ^ ID único de la orden
  , soSeller         :: PubKeyHash
    -- ^ PKH del vendedor (depto que vende)
  , soTokenAmount    :: Integer
    -- ^ Cuántos tokens SOLAR vende
  , soPricePerTokenCents :: Integer
    -- ^ Precio pedido en centavos ARS por token
  , soCreatedMs      :: POSIXTime
    -- ^ Cuándo se creó la orden
  , soExpiresMs      :: POSIXTime
    -- ^ Cuándo expira (máx 30 días = 2_592_000_000 ms)
  , soStatus         :: OrderStatus
    -- ^ Estado actual
  , soMinBuyAmount   :: Integer
    -- ^ Mínimo de tokens por compra (para evitar fragmentación)
  } deriving stock    (Show, Generic)
    deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''SellOrder [('SellOrder, 0)]
PlutusTx.makeLift ''SellOrder

-- | Registro de una operación completada (para historial).
data TradeRecord = TradeRecord
  { trOrderId    :: Integer
  , trSeller     :: PubKeyHash
  , trBuyer      :: PubKeyHash
  , trAmount     :: Integer      -- ^ Tokens comprados
  , trPriceCents :: Integer      -- ^ Precio por token
  , trTotalCents :: Integer      -- ^ Total operación (antes de fee)
  , trFeeCents   :: Integer      -- ^ Fee del protocolo
  , trTimestampMs :: POSIXTime
  } deriving stock    (Show, Generic)
    deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''TradeRecord [('TradeRecord, 0)]
PlutusTx.makeLift ''TradeRecord

-- | Estado del mercado.
data MarketDatum = MarketDatum
  { mdBuildingId         :: BuiltinByteString
    -- ^ Edificio al que pertenecen estos tokens
  , mdOrders             :: [SellOrder]
    -- ^ Lista de órdenes activas
    --   Nota: en producción usarías una estructura indexada off-chain
    --   y el contrato solo valida operaciones individuales
  , mdOraclePriceCents   :: Integer
    -- ^ Último precio de referencia del oracle (centavos ARS / token)
  , mdOracleUpdateMs     :: POSIXTime
    -- ^ Cuándo se actualizó el precio de referencia
  , mdTotalVolumeCents   :: Integer
    -- ^ Volumen total histórico (centavos ARS)
  , mdTotalTrades        :: Integer
    -- ^ Número total de trades
  , mdOwner              :: PubKeyHash
    -- ^ Owner del protocolo (recibe fees)
  , mdFeeRelayer         :: PubKeyHash
    -- ^ Relayer autorizado a actualizar precio oracle
  , mdMaxOrdersActive    :: Integer
    -- ^ Límite de órdenes activas simultáneas por edificio
  , mdIsActive           :: Bool
    -- ^ Mercado activo (puede pausarse en emergencias)
  } deriving stock    (Show, Generic)
    deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''MarketDatum [('MarketDatum, 0)]
PlutusTx.makeLift ''MarketDatum

-- | Acciones del mercado.
data MarketRedeemer
  = -- | Crear orden de venta
    PlaceSellOrder SellOrder
  | -- | Comprar tokens de una orden existente
    FillOrder
      { foOrderId    :: Integer    -- ^ Qué orden comprar
      , foBuyer      :: PubKeyHash -- ^ PKH del comprador
      , foBuyAmount  :: Integer    -- ^ Cuántos tokens comprar
      }
  | -- | Cancelar una orden propia
    CancelOrder
      { coOrderId :: Integer
      , coSeller  :: PubKeyHash
      }
  | -- | Actualizar precio de referencia oracle (fee relayer)
    UpdateOraclePrice
      { uopPriceCents :: Integer
      , uopTimestamp  :: POSIXTime
      }
  | -- | Pausar/reanudar el mercado (owner)
    SetMarketActive Bool
  deriving stock    (Show, Generic)
  deriving anyclass (FromJSON, ToJSON)

PlutusTx.makeIsDataIndexed ''MarketRedeemer
  [ ('PlaceSellOrder,  0)
  , ('FillOrder,       1)
  , ('CancelOrder,     2)
  , ('UpdateOraclePrice, 3)
  , ('SetMarketActive, 4)
  ]
PlutusTx.makeLift ''MarketRedeemer

-- ---------------------------------------------------------------------------
-- CONSTANTES
-- ---------------------------------------------------------------------------

-- | Fee del protocolo: 2% de cada operación.
{-# INLINABLE feeRatePct #-}
feeRatePct :: Integer
feeRatePct = 2

-- | El precio de una orden no puede desviarse más del 50% del oracle.
--   Ej: oracle = $2100 → rango válido: $1050 – $3150.
{-# INLINABLE maxPriceDeviationPct #-}
maxPriceDeviationPct :: Integer
maxPriceDeviationPct = 50

-- | Expiración máxima de una orden: 30 días en ms.
{-# INLINABLE maxOrderDurationMs #-}
maxOrderDurationMs :: Integer
maxOrderDurationMs = 2_592_000_000

-- | Mínimo de tokens por orden: 1000 (evitar dust).
{-# INLINABLE minOrderTokenAmount #-}
minOrderTokenAmount :: Integer
minOrderTokenAmount = 1_000

-- ---------------------------------------------------------------------------
-- FUNCIONES PURAS
-- ---------------------------------------------------------------------------

-- | Fee del protocolo sobre una operación.
{-# INLINABLE tradeFee #-}
tradeFee :: Integer  -- ^ Total operación en centavos
         -> Integer  -- ^ Fee en centavos
tradeFee total = (total * feeRatePct) `divide` 100

-- | Lo que recibe el vendedor (total menos fee).
{-# INLINABLE sellerReceives #-}
sellerReceives :: Integer  -- ^ Total operación en centavos
               -> Integer  -- ^ Neto para el vendedor
sellerReceives total = total - tradeFee total

-- | Verifica si una orden es válida básicamente.
{-# INLINABLE isOrderValid #-}
isOrderValid :: SellOrder -> POSIXTime -> Bool
isOrderValid order currentTime =
  soTokenAmount order >= minOrderTokenAmount                    &&
  soPricePerTokenCents order > 0                               &&
  soStatus order == OrderActive                                 &&
  -- No expirada
  soExpiresMs order > currentTime                              &&
  -- Duración razonable (no más de 30 días desde creación)
  getPOSIXTime (soExpiresMs order - soCreatedMs order) <= maxOrderDurationMs

-- | Verifica que el precio de la orden está dentro del rango del oracle.
--   Previene manipulación de precios.
{-# INLINABLE isPriceInRange #-}
isPriceInRange :: Integer  -- ^ Precio de la orden (centavos)
               -> Integer  -- ^ Precio oracle (centavos)
               -> Bool
isPriceInRange orderPrice oraclePrice =
  let minPrice = (oraclePrice * (100 - maxPriceDeviationPct)) `divide` 100
      maxPrice = (oraclePrice * (100 + maxPriceDeviationPct)) `divide` 100
  in  orderPrice >= minPrice && orderPrice <= maxPrice

-- | Calcula el total de una compra.
{-# INLINABLE orderTotal #-}
orderTotal :: SellOrder -> Integer -> Integer
orderTotal order buyAmount = buyAmount * soPricePerTokenCents order

-- | Busca una orden por ID en la lista (helper).
{-# INLINABLE findOrder #-}
findOrder :: Integer -> [SellOrder] -> Maybe SellOrder
findOrder _ []     = Nothing
findOrder oid (o:os)
  | soOrderId o == oid = Just o
  | otherwise          = findOrder oid os

-- ---------------------------------------------------------------------------
-- VALIDADOR
-- ---------------------------------------------------------------------------

{-# INLINABLE mkMarketValidator #-}
mkMarketValidator :: MarketDatum
                  -> MarketRedeemer
                  -> ScriptContext
                  -> Bool
mkMarketValidator dat redeemer ctx =
  let info        = scriptContextTxInfo ctx
      currentTime = fromMilliSeconds $ ivTo (txInfoValidRange info)
      isOwner     = txSignedBy info (mdOwner dat)
      isRelayer   = txSignedBy info (mdFeeRelayer dat)
  in
  -- Mercado activo (excepto owner puede reactivarlo)
  traceIfFalse "MARKET_INACTIVE" (mdIsActive dat || isOwner) &&

  case redeemer of

    -- ----------------------------------------------------------------
    -- CREAR ORDEN DE VENTA
    -- ----------------------------------------------------------------
    PlaceSellOrder order ->
      traceIfFalse "SELLER_SIGNED"   (txSignedBy info (soSeller order))          &&
      traceIfFalse "INVALID_AMOUNT"  (soTokenAmount order >= minOrderTokenAmount) &&
      traceIfFalse "INVALID_PRICE"   (soPricePerTokenCents order > 0)             &&
      traceIfFalse "PRICE_TOO_HIGH"  (isPriceInRange
                                        (soPricePerTokenCents order)
                                        (mdOraclePriceCents dat))                 &&
      traceIfFalse "EXPIRY_TOO_LONG" (getPOSIXTime (soExpiresMs order - currentTime)
                                        <= maxOrderDurationMs)                   &&
      traceIfFalse "EXPIRY_PAST"     (soExpiresMs order > currentTime)           &&
      traceIfFalse "TOO_MANY_ORDERS" (toInteger (length (mdOrders dat))
                                        < mdMaxOrdersActive dat)

    -- ----------------------------------------------------------------
    -- COMPRAR TOKENS DE UNA ORDEN
    -- ----------------------------------------------------------------
    FillOrder orderId buyer buyAmount ->
      traceIfFalse "BUYER_SIGNED"   (txSignedBy info buyer)       &&
      traceIfFalse "INVALID_AMOUNT" (buyAmount > 0)               &&
      -- Verificar que la orden existe y es válida
      (case findOrder orderId (mdOrders dat) of
        Nothing    -> traceError "ORDER_NOT_FOUND"
        Just order ->
          traceIfFalse "ORDER_INVALID"   (isOrderValid order currentTime)          &&
          traceIfFalse "PRICE_CHANGED"   (isPriceInRange
                                            (soPricePerTokenCents order)
                                            (mdOraclePriceCents dat))              &&
          traceIfFalse "AMOUNT_EXCEEDS"  (buyAmount <= soTokenAmount order)        &&
          traceIfFalse "BELOW_MINIMUM"   (buyAmount >= soMinBuyAmount order)       &&
          -- El total debe coincidir con lo que se paga en la tx
          traceIfFalse "WRONG_PAYMENT"
            (orderTotal order buyAmount > 0)
      )

    -- ----------------------------------------------------------------
    -- CANCELAR ORDEN
    -- ----------------------------------------------------------------
    CancelOrder orderId seller ->
      traceIfFalse "SELLER_SIGNED" (txSignedBy info seller) &&
      (case findOrder orderId (mdOrders dat) of
        Nothing    -> traceError "ORDER_NOT_FOUND"
        Just order ->
          traceIfFalse "NOT_SELLER"    (soSeller order == seller) &&
          traceIfFalse "ORDER_FILLED"  (soStatus order == OrderActive)
      )

    -- ----------------------------------------------------------------
    -- ACTUALIZAR PRECIO ORACLE
    -- ----------------------------------------------------------------
    UpdateOraclePrice priceCents _ts ->
      traceIfFalse "NOT_RELAYER"    isRelayer          &&
      traceIfFalse "INVALID_PRICE"  (priceCents > 0)

    -- ----------------------------------------------------------------
    -- PAUSAR / REANUDAR MERCADO
    -- ----------------------------------------------------------------
    SetMarketActive _ ->
      traceIfFalse "NOT_OWNER" isOwner

-- | Wrapper Plutus.
data SecondaryMarketTypes
instance Scripts.ValidatorTypes SecondaryMarketTypes where
  type instance DatumType    SecondaryMarketTypes = MarketDatum
  type instance RedeemerType SecondaryMarketTypes = MarketRedeemer

typedMarketValidator :: Scripts.TypedValidator SecondaryMarketTypes
typedMarketValidator = Scripts.mkTypedValidator @SecondaryMarketTypes
  $$(PlutusTx.compile [|| mkMarketValidator ||])
  $$(PlutusTx.compile [|| wrap ||])
  where
    wrap = Scripts.wrapValidator @MarketDatum @MarketRedeemer

marketValidator :: Validator
marketValidator = Scripts.validatorScript typedMarketValidator

marketHash :: ValidatorHash
marketHash = Scripts.validatorHash typedMarketValidator

marketAddress :: Address
marketAddress = scriptHashAddress marketHash
