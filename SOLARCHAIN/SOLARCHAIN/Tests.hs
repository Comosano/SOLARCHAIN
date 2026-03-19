{-# LANGUAGE DataKinds          #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings  #-}
{-# LANGUAGE NoImplicitPrelude  #-}

-- | Tests para los contratos SolarChain.
--   Ejecutar con: cabal test
--
--   Cubrimos las funciones puras (sin necesitar emulator de Cardano)
--   y los casos límite de validación.

module Main (main) where

import PlutusTx.Prelude hiding (Semigroup(..), unless, (<>))
import Prelude          (IO, putStrLn, ($), (++), show, String, Bool(..))
import qualified Prelude as P

import EnergyOracle       (FeedState(..), PythFeedId(..), isDataFresh,
                           isConfidenceAcceptable, validateFeed,
                           calculateSavingsARS, applyInflationAdjustment)
import DividendDistributor (DividendBatch(..), BatchStatus(..),
                            dividendForHolder, netSavings, batchIsClaimable)
import SecondaryMarket     (SellOrder(..), OrderStatus(..),
                            tradeFee, sellerReceives, isOrderValid,
                            isPriceInRange)

-- ---------------------------------------------------------------------------
-- HELPERS DE TEST
-- ---------------------------------------------------------------------------

data TestResult = Pass String | Fail String String

runTest :: String -> Bool -> TestResult
runTest name True  = Pass name
runTest name False = Fail name "Assertion failed"

printResult :: TestResult -> IO ()
printResult (Pass name) = putStrLn $ "  ✅ PASS: " ++ name
printResult (Fail name msg) = putStrLn $ "  ❌ FAIL: " ++ name ++ " — " ++ msg

runSuite :: String -> [TestResult] -> IO ()
runSuite suiteName results = do
  putStrLn $ "\n── " ++ suiteName ++ " ──"
  P.mapM_ printResult results
  let passed = P.length [r | r@(Pass _) <- results]
  let total  = P.length results
  putStrLn $ "   " ++ show passed ++ "/" ++ show total ++ " tests passed"

-- ---------------------------------------------------------------------------
-- DATOS DE TEST
-- ---------------------------------------------------------------------------

-- | Feed de electricidad válido.
mockElecFeed :: FeedState
mockElecFeed = FeedState
  { fsId            = FeedElecArs
  , fsPriceCents    = 30_000    -- $300 ARS/kWh (×100)
  , fsConfidencePPM = 5_000     -- 0.5%
  , fsPublishTimeMs = 1_000_000 -- ms POSIX (epoch test)
  , fsOnChainTimeMs = 1_001_000
  , fsExponent      = -2
  }

-- | Feed de ARS/USD válido.
mockArsUsdFeed :: FeedState
mockArsUsdFeed = FeedState
  { fsId            = FeedArsUsd
  , fsPriceCents    = 2_250     -- $22.50 ARS/USD (×100)
  , fsConfidencePPM = 800       -- 0.08%
  , fsPublishTimeMs = 1_000_000
  , fsOnChainTimeMs = 1_001_000
  , fsExponent      = -2
  }

-- | Feed de inflación válido.
mockInflacFeed :: FeedState
mockInflacFeed = FeedState
  { fsId            = FeedInflacionArs
  , fsPriceCents    = 25_000    -- 250% anual (×100)
  , fsConfidencePPM = 30_000    -- 3%
  , fsPublishTimeMs = 1_000_000
  , fsOnChainTimeMs = 1_001_000
  , fsExponent      = -2
  }

-- | Feed con precio de electricidad STALE (muy viejo).
staleFeed :: FeedState
staleFeed = mockElecFeed { fsPublishTimeMs = 0 }  -- epoch 0, muy antiguo

-- | Feed con alta incertidumbre.
lowConfidenceFeed :: FeedState
lowConfidenceFeed = mockElecFeed { fsConfidencePPM = 100_000 }  -- 10%

-- | Batch de dividendos en estado Pending (listo para claim).
mockBatch :: DividendBatch
mockBatch = DividendBatch
  { dbBatchId           = 202603
  , dbPeriodStartMs     = 1_000_000
  , dbPeriodEndMs       = 2_592_000_000
  , dbTotalGenKWh1000   = 21_600_000   -- 21,600 kWh × 1000
  , dbElecPriceCents    = 30_000
  , dbArsUsdCents       = 2_250
  , dbGrossSavingsCents = 648_000_000  -- $6,480,000 ARS (×100)
  , dbNetSavingsCents   = 583_200_000  -- 90% de brutos
  , dbDivPerTokenCents  = 583           -- $5.83 ARS por token (×100)
  , dbTotalTokenSupply  = 1_000_000
  , dbPythValidated     = True
  , dbStatus            = BatchPending
  , dbClaimedCount      = 0
  }

-- | Orden de venta válida.
mockOrder :: SellOrder
mockOrder = SellOrder
  { soOrderId             = 1
  , soSeller              = "aabbccdd"   -- PubKeyHash mock
  , soTokenAmount         = 50_000
  , soPricePerTokenCents  = 210_000      -- $2,100 ARS/token (×100)
  , soCreatedMs           = 1_000_000
  , soExpiresMs           = 604_800_000  -- 7 días después
  , soStatus              = OrderActive
  , soMinBuyAmount        = 1_000
  }

-- ---------------------------------------------------------------------------
-- SUITE: EnergyOracle
-- ---------------------------------------------------------------------------

testEnergyOracle :: [TestResult]
testEnergyOracle =
  [ -- Frescura
    runTest "isDataFresh: dato fresco (1 min de diferencia)" $
      isDataFresh mockElecFeed 1_060_000 120_000

  , runTest "isDataFresh: dato stale (epoch 0, tiempo actual 1M)" $
      P.not $ isDataFresh staleFeed 1_000_000 120_000

  , runTest "isDataFresh: exactamente en el límite" $
      isDataFresh mockElecFeed (1_000_000 + 120_000) 120_000

  , runTest "isDataFresh: un ms después del límite = STALE" $
      P.not $ isDataFresh mockElecFeed (1_000_000 + 120_001) 120_000

    -- Confianza
  , runTest "isConfidenceAcceptable: 0.5% PPM OK" $
      isConfidenceAcceptable mockElecFeed 10_000

  , runTest "isConfidenceAcceptable: 10% PPM rechazado" $
      P.not $ isConfidenceAcceptable lowConfidenceFeed 10_000

  , runTest "isConfidenceAcceptable: exactamente en límite OK" $
      isConfidenceAcceptable (mockElecFeed { fsConfidencePPM = 10_000 }) 10_000

    -- Cálculo de ahorros
  , runTest "calculateSavingsARS: 21600 kWh × $300 ARS = $6.48M" $
      calculateSavingsARS 21_600_000 mockElecFeed P.== 648_000_000

  , runTest "calculateSavingsARS: 0 kWh = $0" $
      calculateSavingsARS 0 mockElecFeed P.== 0

  , runTest "calculateSavingsARS: 1000 kWh × $300 = $300k" $
      calculateSavingsARS 1_000_000 mockElecFeed P.== 30_000_000

    -- Inflación
  , runTest "applyInflationAdjustment: 1 mes al 250% anual" $
      let adjusted = applyInflationAdjustment 1_000_000 mockInflacFeed 1
      in  adjusted P.> 1_000_000  -- debe ser mayor

  , runTest "applyInflationAdjustment: 0 meses = sin cambio" $
      applyInflationAdjustment 1_000_000 mockInflacFeed 0 P.== 1_000_000

    -- validateFeed
  , runTest "validateFeed: feed válido pasa todo" $
      validateFeed mockElecFeed 1_060_000 120_000 10_000

  , runTest "validateFeed: feed stale falla" $
      P.not $ validateFeed staleFeed 1_000_000 120_000 10_000

  , runTest "validateFeed: baja confianza falla" $
      P.not $ validateFeed lowConfidenceFeed 1_060_000 120_000 10_000

  , runTest "validateFeed: precio cero falla" $
      P.not $ validateFeed (mockElecFeed { fsPriceCents = 0 }) 1_060_000 120_000 10_000
  ]

-- ---------------------------------------------------------------------------
-- SUITE: DividendDistributor
-- ---------------------------------------------------------------------------

testDividendDistributor :: [TestResult]
testDividendDistributor =
  [ -- netSavings
    runTest "netSavings: 90% de $648M = $583.2M" $
      netSavings 648_000_000 P.== 583_200_000

  , runTest "netSavings: 90% de 0 = 0" $
      netSavings 0 P.== 0

  , runTest "netSavings: 90% de 100 = 90" $
      netSavings 100 P.== 90

    -- dividendForHolder
  , runTest "dividendForHolder: Depto 5% (50k tokens)" $
      -- 50k / 1M = 5% de $5.832M = $291,600 ARS (×100)
      dividendForHolder mockBatch 50_000 P.== 29_160_000

  , runTest "dividendForHolder: Depto 10% (100k tokens)" $
      dividendForHolder mockBatch 100_000 P.== 58_320_000

  , runTest "dividendForHolder: 0 tokens = 0 dividendo" $
      dividendForHolder mockBatch 0 P.== 0

  , runTest "dividendForHolder: supply 0 = 0 (no division by zero)" $
      dividendForHolder (mockBatch { dbTotalTokenSupply = 0 }) 50_000 P.== 0

  , runTest "dividendForHolder: supply completo (1M tokens)" $
      dividendForHolder mockBatch 1_000_000 P.== 583_200_000

    -- batchIsClaimable
  , runTest "batchIsClaimable: batch Pending + validado + savings > 0" $
      batchIsClaimable mockBatch

  , runTest "batchIsClaimable: batch Open = NO claimable" $
      P.not $ batchIsClaimable (mockBatch { dbStatus = BatchOpen })

  , runTest "batchIsClaimable: no validado por Pyth = NO claimable" $
      P.not $ batchIsClaimable (mockBatch { dbPythValidated = False })

  , runTest "batchIsClaimable: net savings = 0 = NO claimable" $
      P.not $ batchIsClaimable (mockBatch { dbNetSavingsCents = 0 })

  , runTest "batchIsClaimable: batch Paid = NO claimable" $
      P.not $ batchIsClaimable (mockBatch { dbStatus = BatchPaid })
  ]

-- ---------------------------------------------------------------------------
-- SUITE: SecondaryMarket
-- ---------------------------------------------------------------------------

testSecondaryMarket :: [TestResult]
testSecondaryMarket =
  [ -- tradeFee
    runTest "tradeFee: 2% de $2,100 ARS (210k cents)" $
      tradeFee 210_000 P.== 4_200

  , runTest "tradeFee: 2% de $0 = $0" $
      tradeFee 0 P.== 0

  , runTest "tradeFee: 2% redondea hacia abajo" $
      tradeFee 101 P.== 2   -- 2.02 → 2

    -- sellerReceives
  , runTest "sellerReceives: 98% de 210k = 205,800" $
      sellerReceives 210_000 P.== 205_800

  , runTest "sellerReceives: fee + net = total" $
      let total = 210_000
      in  tradeFee total + sellerReceives total P.== total

    -- isPriceInRange
  , runTest "isPriceInRange: precio igual al oracle OK" $
      isPriceInRange 210_000 210_000

  , runTest "isPriceInRange: 50% encima del oracle OK" $
      isPriceInRange 315_000 210_000

  , runTest "isPriceInRange: 50% abajo del oracle OK" $
      isPriceInRange 105_000 210_000

  , runTest "isPriceInRange: 51% encima = FUERA DE RANGO" $
      P.not $ isPriceInRange 317_101 210_000

  , runTest "isPriceInRange: 51% abajo = FUERA DE RANGO" $
      P.not $ isPriceInRange 102_899 210_000

  , runTest "isPriceInRange: precio 0 = FUERA DE RANGO" $
      P.not $ isPriceInRange 0 210_000

    -- isOrderValid (sin emulator: usamos timestamps fijos)
  , runTest "isOrderValid: orden activa con tokens suficientes" $
      isOrderValid mockOrder 2_000_000  -- tiempo < expiración

  , runTest "isOrderValid: orden expirada" $
      P.not $ isOrderValid mockOrder 604_800_001  -- tiempo > expiración

  , runTest "isOrderValid: tokens por debajo del mínimo" $
      P.not $ isOrderValid (mockOrder { soTokenAmount = 999 }) 2_000_000

  , runTest "isOrderValid: estado Filled = inválida" $
      P.not $ isOrderValid (mockOrder { soStatus = OrderFilled }) 2_000_000

  , runTest "isOrderValid: precio cero = inválida" $
      P.not $ isOrderValid (mockOrder { soPricePerTokenCents = 0 }) 2_000_000
  ]

-- ---------------------------------------------------------------------------
-- MAIN
-- ---------------------------------------------------------------------------

main :: IO ()
main = do
  putStrLn "\n╔══════════════════════════════════════════════╗"
  putStrLn   "║  SOLARCHAIN — Test Suite (Buildathon 2026)  ║"
  putStrLn   "╚══════════════════════════════════════════════╝"

  runSuite "EnergyOracle.hs" testEnergyOracle
  runSuite "DividendDistributor.hs" testDividendDistributor
  runSuite "SecondaryMarket.hs" testSecondaryMarket

  let allTests = testEnergyOracle ++ testDividendDistributor ++ testSecondaryMarket
  let passed   = P.length [r | r@(Pass _) <- allTests]
  let total    = P.length allTests

  putStrLn $ "\n══════════════════════════════════════════════"
  putStrLn $ "TOTAL: " ++ show passed ++ "/" ++ show total ++ " tests passed"
  if passed P.== total
    then putStrLn "🎉 ALL TESTS PASSED — Ready for Buildathon!"
    else putStrLn "⚠️  Some tests failed — review before submitting"
  putStrLn ""
