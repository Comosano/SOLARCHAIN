#!/usr/bin/env bash
# =============================================================================
# SolarChain — Setup Completo en Cardano Preprod
# Paso a paso: genera PKH → inyecta en datums → construye tx → submit
# =============================================================================
# Uso:
#   chmod +x scripts/setup_preprod.sh
#   bash scripts/setup_preprod.sh
#
# Requiere:
#   - cardano-cli instalado
#   - cardano-address instalado (para generar PKH)
#   - Wallet con fondos en Preprod (testnet faucet)
#   - Nodo Cardano corriendo (o BLOCKFROST_API_KEY configurado)
# =============================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

log()     { echo -e "${CYAN}[$(date +%H:%M:%S)]${NC} $*"; }
success() { echo -e "${GREEN}✅ $*${NC}"; }
warn()    { echo -e "${YELLOW}⚠️  $*${NC}"; }
error()   { echo -e "${RED}❌ $*${NC}"; exit 1; }
header()  { echo -e "\n${BOLD}${CYAN}══════════════════════════════════════════${NC}"; \
            echo -e "${BOLD}${CYAN}  $*${NC}"; \
            echo -e "${BOLD}${CYAN}══════════════════════════════════════════${NC}\n"; }

# ─── Configuración — editar antes de correr ─────────────────────────────────
TESTNET_MAGIC=1
SCRIPTS_DIR="scripts/out"
DATUMS_DIR="datums"
KEYS_DIR="keys"
WORK_DIR="tmp"

# Faucet Preprod: https://docs.cardano.org/cardano-testnet/tools/faucet
# Pedir tADA (test ADA) para pagar fees

mkdir -p "$KEYS_DIR" "$WORK_DIR" "$SCRIPTS_DIR"

# ─── Paso 0: Verificar tools ─────────────────────────────────────────────────
header "Paso 0: Verificar dependencias"

command -v cardano-cli  &>/dev/null || error "cardano-cli no encontrado"
command -v jq           &>/dev/null || error "jq no encontrado"

CARDANO_CLI_VER=$(cardano-cli --version | head -1)
success "cardano-cli: $CARDANO_CLI_VER"

# ─── Paso 1: Generar claves ──────────────────────────────────────────────────
header "Paso 1: Generar claves (Owner, Relayer, Deptos)"

generate_key() {
  local NAME=$1
  local DIR="$KEYS_DIR/$NAME"
  mkdir -p "$DIR"

  if [ -f "$DIR/payment.skey" ]; then
    warn "$NAME: claves ya existen, reutilizando"
  else
    cardano-cli address key-gen \
      --verification-key-file "$DIR/payment.vkey" \
      --signing-key-file       "$DIR/payment.skey"
    log "$NAME: claves generadas"
  fi

  # Obtener address
  cardano-cli address build \
    --payment-verification-key-file "$DIR/payment.vkey" \
    --testnet-magic $TESTNET_MAGIC \
    --out-file "$DIR/payment.addr"

  # Obtener PubKeyHash
  local PKH
  PKH=$(cardano-cli address key-hash \
    --payment-verification-key-file "$DIR/payment.vkey")

  echo "$PKH" > "$DIR/payment.pkh"
  success "$NAME → PKH: $PKH"
  success "$NAME → ADDR: $(cat "$DIR/payment.addr")"
}

generate_key "owner"
generate_key "relayer"
generate_key "depto_101"
generate_key "depto_102"
generate_key "depto_103"
generate_key "depto_201"
generate_key "depto_301"

# ─── Paso 2: Leer PKHs ───────────────────────────────────────────────────────
header "Paso 2: Cargar PubKeyHashes"

OWNER_PKH=$(cat "$KEYS_DIR/owner/payment.pkh")
RELAYER_PKH=$(cat "$KEYS_DIR/relayer/payment.pkh")
DEPTO_101_PKH=$(cat "$KEYS_DIR/depto_101/payment.pkh")

log "Owner PKH:   $OWNER_PKH"
log "Relayer PKH: $RELAYER_PKH"
log "Depto101 PKH: $DEPTO_101_PKH"

# ─── Paso 3: Inyectar PKHs en datums ─────────────────────────────────────────
header "Paso 3: Preparar datums con PKHs reales"

inject_pkh() {
  local TEMPLATE=$1
  local OUTPUT=$2

  sed \
    -e "s/OWNER_PUBKEY_HASH_HEX_AQUI/$OWNER_PKH/g"     \
    -e "s/RELAYER_PUBKEY_HASH_HEX_AQUI/$RELAYER_PKH/g"  \
    -e "s/FEE_RECIPIENT_PUBKEY_HASH_HEX_AQUI/$OWNER_PKH/g" \
    -e "s/DEPTO_101_PUBKEY_HASH_HEX/$DEPTO_101_PKH/g"   \
    "$TEMPLATE" > "$OUTPUT"

  success "Datum preparado: $OUTPUT"
}

inject_pkh "$DATUMS_DIR/01_solar_token_init.json"       "$WORK_DIR/datum_solar_token.json"
inject_pkh "$DATUMS_DIR/02_energy_oracle_init.json"     "$WORK_DIR/datum_energy_oracle.json"
inject_pkh "$DATUMS_DIR/03_dividend_distributor_init.json" "$WORK_DIR/datum_dividend_dist.json"
inject_pkh "$DATUMS_DIR/04_secondary_market_init.json"  "$WORK_DIR/datum_secondary_market.json"

# Hash de cada datum (necesario para las txs)
for DATUM in solar_token energy_oracle dividend_dist secondary_market; do
  HASH=$(cardano-cli transaction hash-script-data \
    --script-data-file "$WORK_DIR/datum_${DATUM}.json")
  echo "$HASH" > "$WORK_DIR/hash_${DATUM}.txt"
  success "Hash datum $DATUM: $HASH"
done

# ─── Paso 4: Compilar y serializar contratos ─────────────────────────────────
header "Paso 4: Compilar contratos Plutus"

if [ ! -f "$SCRIPTS_DIR/solar-token.plutus" ]; then
  log "Corriendo cabal run solarchain-deploy..."
  cabal run solarchain-deploy 2>&1 | tail -20
  success "Contratos serializados en $SCRIPTS_DIR/"
else
  warn "Archivos .plutus ya existen, reutilizando"
fi

# Calcular direcciones de los scripts
for CONTRACT in "solar-token" "energy-oracle" "dividend-dist" "secondary-market"; do
  ADDR=$(cardano-cli address build \
    --payment-script-file "$SCRIPTS_DIR/${CONTRACT}.plutus" \
    --testnet-magic $TESTNET_MAGIC)
  echo "$ADDR" > "$WORK_DIR/addr_${CONTRACT}.txt"
  success "Addr $CONTRACT: $ADDR"
done

SOLAR_TOKEN_ADDR=$(cat "$WORK_DIR/addr_solar-token.txt")
ORACLE_ADDR=$(cat "$WORK_DIR/addr_energy-oracle.txt")
DIST_ADDR=$(cat "$WORK_DIR/addr_dividend-dist.txt")
MARKET_ADDR=$(cat "$WORK_DIR/addr_secondary-market.txt")

# ─── Paso 5: Check balance del owner ─────────────────────────────────────────
header "Paso 5: Verificar fondos (owner wallet)"

OWNER_ADDR=$(cat "$KEYS_DIR/owner/payment.addr")

echo "Owner address: $OWNER_ADDR"
echo ""
echo "  Para fondear la wallet, ir a:"
echo "  https://docs.cardano.org/cardano-testnet/tools/faucet"
echo "  Network: Preview/Preprod | Pegar la address de arriba"
echo ""

if [ -S "${CARDANO_NODE_SOCKET_PATH:-/dev/null}" ]; then
  cardano-cli query utxo \
    --address "$OWNER_ADDR" \
    --testnet-magic $TESTNET_MAGIC
else
  warn "Node socket no disponible. Verificar fondos en:"
  warn "https://preprod.cardanoscan.io/address/$OWNER_ADDR"
  warn ""
  warn "Continuar con: SKIP_BALANCE_CHECK=1 bash scripts/setup_preprod.sh"

  [ "${SKIP_BALANCE_CHECK:-0}" = "1" ] || {
    echo ""
    echo "Esperando confirmación manual..."
    read -rp "¿Tenés fondos en la wallet? (y/n): " CONFIRM
    [[ "$CONFIRM" == "y" ]] || error "Fondear la wallet primero"
  }
fi

# ─── Paso 6: Deploy SolarChainToken ─────────────────────────────────────────
header "Paso 6: Deploy SolarChainToken"

# Obtener UTXO para pagar la tx
if [ -S "${CARDANO_NODE_SOCKET_PATH:-/dev/null}" ]; then
  cardano-cli query utxo \
    --address "$OWNER_ADDR" \
    --testnet-magic $TESTNET_MAGIC \
    --out-file "$WORK_DIR/utxo_owner.json"

  # Tomar el primer UTXO disponible
  TX_IN=$(jq -r 'to_entries[0] | "\(.key)"' "$WORK_DIR/utxo_owner.json")
  log "Usando UTXO: $TX_IN"
else
  warn "Sin nodo: skipping deploy on-chain. Mostrando comando de referencia."
  TX_IN="<TX_HASH>#0"
fi

DATUM_HASH_SOLAR=$(cat "$WORK_DIR/hash_solar_token.txt")

# Min ADA para UTXO con datum en script address: ~2 ADA
echo ""
echo "  Comando para deployar SolarChainToken:"
echo ""
echo "  cardano-cli transaction build \\"
echo "    --testnet-magic $TESTNET_MAGIC \\"
echo "    --tx-in $TX_IN \\"
echo "    --tx-out \"$SOLAR_TOKEN_ADDR+2000000\" \\"
echo "    --tx-out-datum-hash $DATUM_HASH_SOLAR \\"
echo "    --change-address $OWNER_ADDR \\"
echo "    --out-file $WORK_DIR/tx_solar_token.body"
echo ""
echo "  cardano-cli transaction sign \\"
echo "    --signing-key-file $KEYS_DIR/owner/payment.skey \\"
echo "    --testnet-magic $TESTNET_MAGIC \\"
echo "    --tx-body-file $WORK_DIR/tx_solar_token.body \\"
echo "    --out-file $WORK_DIR/tx_solar_token.signed"
echo ""
echo "  cardano-cli transaction submit \\"
echo "    --testnet-magic $TESTNET_MAGIC \\"
echo "    --tx-file $WORK_DIR/tx_solar_token.signed"

# Auto-ejecutar si hay nodo
if [ -S "${CARDANO_NODE_SOCKET_PATH:-/dev/null}" ] && [ "$TX_IN" != "<TX_HASH>#0" ]; then
  cardano-cli transaction build \
    --testnet-magic $TESTNET_MAGIC \
    --tx-in "$TX_IN" \
    --tx-out "$SOLAR_TOKEN_ADDR+2000000" \
    --tx-out-datum-hash "$DATUM_HASH_SOLAR" \
    --change-address "$OWNER_ADDR" \
    --out-file "$WORK_DIR/tx_solar_token.body"

  cardano-cli transaction sign \
    --signing-key-file "$KEYS_DIR/owner/payment.skey" \
    --testnet-magic $TESTNET_MAGIC \
    --tx-body-file "$WORK_DIR/tx_solar_token.body" \
    --out-file "$WORK_DIR/tx_solar_token.signed"

  cardano-cli transaction submit \
    --testnet-magic $TESTNET_MAGIC \
    --tx-file "$WORK_DIR/tx_solar_token.signed"

  TX_ID=$(cardano-cli transaction txid --tx-file "$WORK_DIR/tx_solar_token.signed")
  success "SolarChainToken deployed! TX: $TX_ID"
  success "Ver en: https://preprod.cardanoscan.io/transaction/$TX_ID"
fi

# ─── Paso 7: Resumen final ───────────────────────────────────────────────────
header "Resumen — Contratos Deployados"

echo ""
echo "  ┌─────────────────────────────────────────────────────────────┐"
echo "  │  CONTRATO              │  DIRECCIÓN (PREPROD)               │"
echo "  ├─────────────────────────────────────────────────────────────┤"
echo "  │  SolarChainToken       │  $(cat "$WORK_DIR/addr_solar-token.txt" | cut -c1-36)...  │"
echo "  │  EnergyOracle          │  $(cat "$WORK_DIR/addr_energy-oracle.txt" | cut -c1-36)...  │"
echo "  │  DividendDistributor   │  $(cat "$WORK_DIR/addr_dividend-dist.txt" | cut -c1-36)...  │"
echo "  │  SecondaryMarket       │  $(cat "$WORK_DIR/addr_secondary-market.txt" | cut -c1-36)...  │"
echo "  └─────────────────────────────────────────────────────────────┘"
echo ""
echo "  Owner PKH:   $OWNER_PKH"
echo "  Relayer PKH: $RELAYER_PKH"
echo ""
echo "  Deptos:"
for D in depto_101 depto_102 depto_103 depto_201 depto_301; do
  PKH=$(cat "$KEYS_DIR/$D/payment.pkh")
  echo "    $D: $PKH"
done
echo ""

echo -e "${BOLD}${GREEN}"
echo "  ╔══════════════════════════════════════════════════════╗"
echo "  ║  Setup completado — SolarChain Buildathon 2026      ║"
echo "  ║  Próximo paso: bash scripts/demo.sh                 ║"
echo "  ╚══════════════════════════════════════════════════════╝"
echo -e "${NC}"
