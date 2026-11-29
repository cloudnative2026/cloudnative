#!/usr/bin/env bash
# Adds the ms-bff, ms-report and ms-audit routes to the existing HTTP API.
# Existing routes (catalog, orders, notifications) are not touched; routes that
# already exist are skipped, so the script can be re-run safely.
#
# Usage: ./api-gateway-routes.sh <analytics-ec2-public-host> [api-id]
set -euo pipefail

ANALYTICS_HOST="${1:?Uso: $0 <host-publico-ec2-analytics> [api-id]}"
API_ID="${2:-u1ckcthd4l}"

add_route() {  # $1 = path prefix, $2 = service port
  local route_key="ANY $1/{proxy+}"
  if aws apigatewayv2 get-routes --api-id "$API_ID" \
      --query "Items[?RouteKey=='$route_key'].RouteId" --output text | grep -q .; then
    echo "Ya existe: $route_key"
    return
  fi
  local integration_id
  integration_id=$(aws apigatewayv2 create-integration --api-id "$API_ID" \
    --integration-type HTTP_PROXY --integration-method ANY \
    --integration-uri "http://$ANALYTICS_HOST:$2$1/{proxy}" \
    --payload-format-version 1.0 --query IntegrationId --output text)
  aws apigatewayv2 create-route --api-id "$API_ID" \
    --route-key "$route_key" --target "integrations/$integration_id" > /dev/null
  echo "Creada: $route_key -> http://$ANALYTICS_HOST:$2$1/{proxy}"
}

add_route /api/v1/bff    8085
add_route /api/v1/report 8084
add_route /api/v1/audit  8083

if [ "$(aws apigatewayv2 get-stage --api-id "$API_ID" --stage-name '$default' --query AutoDeploy --output text)" != "True" ]; then
  aws apigatewayv2 create-deployment --api-id "$API_ID" --stage-name '$default' > /dev/null
  echo "Stage \$default desplegado."
fi

echo "Prueba (debe responder 401 sin token):"
echo "  curl -i https://$API_ID.execute-api.\$AWS_REGION.amazonaws.com/api/v1/bff/audit/event-types"
