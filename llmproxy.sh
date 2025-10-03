#!/usr/bin/env bash

# OpenAI-compatible API Proxy with Dynamic Routing (Bash Edition)
#
# This script acts as a proxy for OpenAI-compatible endpoints with dynamic routing
# based on URL path. It filters out unsupported parameters to avoid errors.
#
# Works out of the box with automatic configuration - no manual setup needed!
# The proxy automatically detects providers, filters incompatible parameters, handles
# authentication headers, and manages streaming. Most users won't need to configure anything.
#
# Key Features:
# - Dynamic routing based on URL path (embed target hostname in path)
# - Model override via path (ignores model in request body)
# - API key override via path (overrides Authorization header)
# - Automatic provider detection (OpenAI, Azure, Anthropic, Ollama)
# - Automatic filtering of unsupported parameters by provider and model
# - Streaming control (disable/convert to fake SSE format)
# - HTTP debug mode for troubleshooting
# - Automatic protocol detection (HTTP for localhost, HTTPS for remote)
# - Support for multiple providers with different auth methods
#
# Environment Variables (Optional - defaults work for most use cases):
#   PORT                 - Server port (default: 8080)
#   DEBUG_HTTP           - Set to 1 to log full HTTP request/response (default: 0)
#   DISABLE_STREAMING    - Set to 1 to force stream=false in requests (default: 1)
#   FAKE_STREAMING       - Set to 1 to convert JSON responses to SSE format (default: 0)
#                          Note: Auto-enabled when client requests streaming
#
# Requirements:
#   - socat (for HTTP server)
#   - curl (for HTTP client)
#   - jq (for JSON processing)
#
# Usage:
#     ./llmproxy.sh [PORT]
#     Default port: 8080
#
# URL Format:
#     http://localhost:PORT/[apikey:KEY]/[model:MODEL]/HOSTNAME/API_PATH
#
# Examples:
#     ./llmproxy.sh 8080
#     curl http://localhost:8080/api.openai.com/v1/chat/completions
#     curl http://localhost:8080/model:gpt-4/api.openai.com/v1/chat/completions
#     curl http://localhost:8080/apikey:sk-abc/api.openai.com/v1/chat/completions
#     curl http://localhost:8080/model:llama3/localhost:11434/v1/chat/completions
#
# Supported Providers:
#   - OpenAI (api.openai.com)
#   - Azure OpenAI (*.openai.azure.com)
#   - Anthropic (api.anthropic.com)
#   - Ollama (localhost or custom host)
#   - Any OpenAI-compatible endpoint
#
# Parameter Filtering:
#   The proxy automatically removes unsupported parameters based on provider/model:
#   - Azure GPT-5: removes temperature, top_p, reasoning_effort
#   - Azure GPT-4/3.5: removes reasoning_effort, parallel_tool_calls
#   - Anthropic: removes reasoning_effort, parallel_tool_calls, logprobs, top_logprobs
#   - Ollama: removes reasoning_effort, parallel_tool_calls, logprobs, top_logprobs
#
# Limitations:
#   - Responses are buffered (not true streaming)
#   - Use FAKE_STREAMING=1 to simulate SSE streaming format for clients that require it

set -euo pipefail

PORT="${1:-8080}"
TEMP_DIR="/tmp/llmproxy-$$"
SERVER_PID=""
CLEANUP_DONE=0
DEBUG_HTTP="${DEBUG_HTTP:-0}"  # Set DEBUG_HTTP=1 to log full HTTP request/response
DISABLE_STREAMING="${DISABLE_STREAMING:-1}"  # Set DISABLE_STREAMING=0 to allow streaming (default: disable)
FAKE_STREAMING="${FAKE_STREAMING:-0}"  # Set FAKE_STREAMING=1 to convert non-streaming to SSE format

# ANSI color codes
COLOR_RESET='\033[0m'
COLOR_RED='\033[0;31m'
COLOR_GREEN='\033[0;32m'
COLOR_YELLOW='\033[0;33m'
COLOR_BLUE='\033[0;34m'
COLOR_MAGENTA='\033[0;35m'
COLOR_CYAN='\033[0;36m'
COLOR_GRAY='\033[0;90m'

# Create temporary directory for request processing
mkdir -p "$TEMP_DIR"

# Cleanup on exit
cleanup() {
    # Prevent multiple cleanups
    if [[ $CLEANUP_DONE -eq 1 ]]; then
        return
    fi
    CLEANUP_DONE=1

    rm -rf "$TEMP_DIR"
    if [[ -n "$SERVER_PID" ]]; then
        log_info "Shutting down server (PID: $SERVER_PID)..."
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

log() {
    echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2
}

log_info() {
    log "${COLOR_BLUE}INFO${COLOR_RESET}  $*"
}

log_success() {
    log "${COLOR_GREEN}✓${COLOR_RESET}     $*"
}

log_error() {
    log "${COLOR_RED}ERROR${COLOR_RESET} $*"
}

log_warn() {
    log "${COLOR_YELLOW}WARN${COLOR_RESET}  $*"
}

log_request() {
    log "${COLOR_CYAN}→${COLOR_RESET}     $*"
}

log_debug() {
    log "${COLOR_GRAY}DEBUG${COLOR_RESET} $*"
}

# Parse dynamic target from path
# Returns: target_url|api_path|model_override|apikey_override
parse_path() {
    local path="$1"

    # Remove leading slash
    path="${path#/}"

    # Check for empty path
    if [[ -z "$path" ]]; then
        echo "|||"
        return 1
    fi

    local model_override=""
    local apikey_override=""
    local parts
    IFS='/' read -ra parts <<< "$path"
    local idx=0

    # Process override prefixes
    while [[ $idx -lt ${#parts[@]} ]]; do
        local part="${parts[$idx]}"
        if [[ "$part" == apikey:* ]]; then
            apikey_override="${part#apikey:}"
            ((idx++))
        elif [[ "$part" == model:* ]]; then
            model_override="${part#model:}"
            ((idx++))
        else
            break
        fi
    done

    # Need at least hostname and path
    if [[ $((idx + 2)) -gt ${#parts[@]} ]]; then
        echo "|||"
        return 1
    fi

    # Extract hostname and remaining path
    local hostname="${parts[$idx]}"
    ((idx++))

    # Rebuild the API path from remaining parts
    local api_path=""
    while [[ $idx -lt ${#parts[@]} ]]; do
        api_path+="/${parts[$idx]}"
        ((idx++))
    done

    # Handle empty path
    if [[ -z "$api_path" ]]; then
        api_path="/"
    fi

    # Validate hostname
    if [[ ! "$hostname" =~ ^[a-zA-Z0-9]([a-zA-Z0-9\.\-]*[a-zA-Z0-9])?(:[0-9]+)?$ ]]; then
        echo "|||"
        return 1
    fi

    # Determine protocol
    local protocol="https"
    if [[ "$hostname" =~ ^localhost || "$hostname" =~ ^127\.0\.0\.1 || "$hostname" =~ : ]]; then
        protocol="http"
    fi

    local target_url="${protocol}://${hostname}"

    echo "${target_url}|${api_path}|${model_override}|${apikey_override}"
    return 0
}

# Detect provider based on URL and model
detect_provider() {
    local target_url="$1"
    local model="${2:-}"

    local target_url_lower=$(echo "$target_url" | tr '[:upper:]' '[:lower:]')
    local model_lower=$(echo "$model" | tr '[:upper:]' '[:lower:]')

    if [[ "$target_url_lower" == *"azure"* || "$target_url_lower" == *".openai.azure.com"* ]]; then
        echo "azure"
    elif [[ "$target_url_lower" == *"anthropic"* || "$target_url_lower" == *"claude"* ]]; then
        echo "anthropic"
    elif [[ "$target_url_lower" == *"localhost"* || "$target_url_lower" == *"127.0.0.1"* ]]; then
        echo "ollama"
    elif [[ "$target_url_lower" == *"api.openai.com"* ]]; then
        echo "openai"
    elif [[ "$model_lower" == gpt-5* ]]; then
        echo "azure"
    elif [[ "$model_lower" == *"claude"* ]]; then
        echo "anthropic"
    elif [[ "$model_lower" == gpt* ]]; then
        echo "azure"
    else
        echo "openai"
    fi
}

# Filter unsupported parameters
filter_params() {
    local payload="$1"
    local provider="$2"
    local model="$3"

    # Check if jq is available
    if ! command -v jq &> /dev/null; then
        echo "$payload"
        return 0
    fi

    local filtered="$payload"
    local removed_params=()

    # Define unsupported parameters by provider and model
    case "$provider" in
        azure)
            if [[ "$model" == gpt-5* ]]; then
                # GPT-5 models don't support temperature, top_p, reasoning_effort
                for param in temperature top_p reasoning_effort; do
                    if echo "$filtered" | jq -e ".$param" &>/dev/null; then
                        filtered=$(echo "$filtered" | jq "del(.$param)")
                        removed_params+=("$param")
                    fi
                done
            elif [[ "$model" == gpt-4* ]]; then
                for param in reasoning_effort parallel_tool_calls; do
                    if echo "$filtered" | jq -e ".$param" &>/dev/null; then
                        filtered=$(echo "$filtered" | jq "del(.$param)")
                        removed_params+=("$param")
                    fi
                done
            elif [[ "$model" == gpt-3.5* ]]; then
                for param in reasoning_effort parallel_tool_calls; do
                    if echo "$filtered" | jq -e ".$param" &>/dev/null; then
                        filtered=$(echo "$filtered" | jq "del(.$param)")
                        removed_params+=("$param")
                    fi
                done
            else
                # Default azure
                if echo "$filtered" | jq -e ".reasoning_effort" &>/dev/null; then
                    filtered=$(echo "$filtered" | jq "del(.reasoning_effort)")
                    removed_params+=("reasoning_effort")
                fi
            fi
            ;;
        anthropic)
            for param in reasoning_effort parallel_tool_calls logprobs top_logprobs; do
                if echo "$filtered" | jq -e ".$param" &>/dev/null; then
                    filtered=$(echo "$filtered" | jq "del(.$param)")
                    removed_params+=("$param")
                fi
            done
            ;;
        ollama)
            for param in reasoning_effort parallel_tool_calls logprobs top_logprobs; do
                if echo "$filtered" | jq -e ".$param" &>/dev/null; then
                    filtered=$(echo "$filtered" | jq "del(.$param)")
                    removed_params+=("$param")
                fi
            done
            ;;
    esac

    if [[ ${#removed_params[@]} -gt 0 ]]; then
        log_warn "Filtered out unsupported parameters for $provider/$model: ${removed_params[*]}"
    fi

    echo "$filtered"
}

# Handle HTTP request
handle_request() {
    local request_file="$TEMP_DIR/request-$$-$RANDOM"
    local headers_file="$TEMP_DIR/headers-$$-$RANDOM"
    local body_file="$TEMP_DIR/body-$$-$RANDOM"

    # Read the HTTP request
    local request_line
    read -r request_line

    # Parse request line (METHOD PATH HTTP/VERSION)
    local method path http_version
    read -r method path http_version <<< "$request_line"

    log_request "Received: $method $path"

    # Debug: log request if enabled
    if [[ "$DEBUG_HTTP" == "1" ]]; then
        log_debug "=== REQUEST LINE ==="
        log_debug "  $method $path $http_version"
    fi

    # Read headers into separate files
    local headers_raw=""
    while IFS=': ' read -r key value; do
        # Remove carriage return
        value="${value%$'\r'}"
        key="${key%$'\r'}"

        # Break on empty line (end of headers)
        [[ -z "$key" ]] && break

        # Store headers as newline-separated key:value pairs (lowercase key for bash 3.2 compat)
        key=$(echo "$key" | tr '[:upper:]' '[:lower:]')
        headers_raw+="${key}:${value}"$'\n'
    done

    # Debug: log request headers if enabled
    if [[ "$DEBUG_HTTP" == "1" ]]; then
        log_debug "=== REQUEST HEADERS ==="
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            log_debug "  $line"
        done <<< "$headers_raw"
    fi

    # Helper function to get header value
    get_header() {
        local header_name="$1"
        echo "$headers_raw" | grep -i "^${header_name}:" | head -n1 | cut -d: -f2- | sed 's/^ *//'
    }

    # Read body if Content-Length is specified
    local body=""
    local content_length=$(get_header "content-length")
    if [[ -n "$content_length" ]] && [[ "$content_length" -gt 0 ]]; then
        # Read body in larger chunks for efficiency
        body=$(dd bs=1024 count=$(((content_length + 1023) / 1024)) 2>/dev/null | head -c "$content_length")

        # Debug: log request body if enabled
        if [[ "$DEBUG_HTTP" == "1" ]]; then
            log_debug "=== REQUEST BODY ==="
            if [[ ${#body} -le 1000 ]]; then
                log_debug "  $body"
            else
                log_debug "  ${body:0:1000}"
                log_debug "  ... ($(( ${#body} - 1000 )) more bytes)"
            fi
        fi
    fi

    # Parse the path
    local parse_result
    if ! parse_result=$(parse_path "$path"); then
        log_error "Invalid request path"
        echo -e "HTTP/1.1 400 Bad Request\r"
        echo -e "Content-Type: application/json\r"
        echo -e "\r"
        echo -e '{"error":"Invalid request path. Use format: /hostname.com/api/path or /apikey:key/model:model-name/hostname.com/api/path"}\r'
        return
    fi

    IFS='|' read -r target_url api_path model_override apikey_override <<< "$parse_result"

    if [[ -z "$target_url" ]]; then
        log_error "Could not parse target URL"
        echo -e "HTTP/1.1 400 Bad Request\r"
        echo -e "Content-Type: application/json\r"
        echo -e "\r"
        echo -e '{"error":"Invalid request path"}\r'
        return
    fi

    local full_url="${target_url}${api_path}"
    log_info "Routing $method $path -> $full_url"

    [[ -n "$model_override" ]] && log_debug "Model override from path: $model_override"
    [[ -n "$apikey_override" ]] && log_debug "API key override from path: ${apikey_override:0:8}..."

    # Track if client originally requested streaming
    local originally_streaming="false"

    # Process body for model override and parameter filtering
    if [[ -n "$body" ]] && [[ "$body" == {* ]]; then
        # Override model if specified
        if [[ -n "$model_override" ]]; then
            if command -v jq &> /dev/null; then
                local original_model=$(echo "$body" | jq -r '.model // "none"')
                body=$(echo "$body" | jq --arg model "$model_override" '.model = $model')
                log_debug "Overriding model: $original_model -> $model_override"
            fi
        fi

        # Disable streaming if configured (bash proxy can't handle streaming properly)
        if [[ "$DISABLE_STREAMING" == "1" ]]; then
            if command -v jq &> /dev/null; then
                local has_stream=$(echo "$body" | jq -r '.stream // "false"')
                if [[ "$has_stream" == "true" ]]; then
                    originally_streaming="true"
                    body=$(echo "$body" | jq '.stream = false')
                    log_debug "Disabled streaming in request (stream: true -> false)"
                fi
            fi
        fi

        # Filter parameters for completions endpoints
        if [[ "$api_path" == */chat/completions || "$api_path" == */completions ]]; then
            if command -v jq &> /dev/null; then
                local model=$(echo "$body" | jq -r '.model // ""')
                local provider=$(detect_provider "$target_url" "$model")
                log_debug "Detected provider: $provider, model: $model"
                body=$(filter_params "$body" "$provider" "$model")
            fi
        fi
    fi

    # Build curl command
    # -N/--no-buffer disables output buffering for streaming responses
    # -i includes headers (needed to forward status codes properly)
    # -D saves headers to separate file for processing
    local headers_out="$TEMP_DIR/response-headers-$$-$RANDOM"
    local curl_args=(-X "$method" -s -D "$headers_out" -N --max-time 120 --connect-timeout 10)

    # Forward headers (excluding host, content-length)
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        local key="${line%%:*}"
        local value="${line#*:}"
        value="${value# }"  # Remove leading space

        if [[ "$key" != "host" && "$key" != "content-length" ]]; then
            curl_args+=(-H "${key}: ${value}")
        fi
    done <<< "$headers_raw"

    # Override Authorization header if API key specified
    if [[ -n "$apikey_override" ]]; then
        local provider=$(detect_provider "$target_url" "")
        if [[ "$provider" == "anthropic" ]]; then
            curl_args+=(-H "x-api-key: $apikey_override")
        else
            curl_args+=(-H "Authorization: Bearer $apikey_override")
        fi
    fi

    # Add body if present
    if [[ -n "$body" ]]; then
        curl_args+=(-H "Content-Type: application/json")
        curl_args+=(--data-raw "$body")
    fi

    # Make the request
    curl_args+=("$full_url")

    # Debug: log the curl command (without sensitive data)
    log_debug "Executing curl to $full_url"

    # Execute curl and forward response directly (without buffering)
    # We need to capture stderr separately to handle errors
    local temp_error="$TEMP_DIR/curl-error-$$-$RANDOM"
    local temp_output="$TEMP_DIR/curl-output-$$-$RANDOM"

    # Run curl and save output to temp file first to avoid broken pipe with socat
    if curl "${curl_args[@]}" > "$temp_output" 2>"$temp_error"; then
        # Debug: log response info
        local response_size=$(wc -c < "$temp_output" 2>/dev/null || echo "0")
        local status_line=$(head -n1 "$headers_out" 2>/dev/null || echo "HTTP/1.1 200 OK")
        local content_type=$(grep -i "^content-type:" "$headers_out" | head -n1 | cut -d: -f2- | sed 's/^ *//')

        log_debug "Response received: $response_size bytes body, Status: $status_line"

        # Warn about streaming responses
        if [[ "$content_type" == *"text/event-stream"* ]]; then
            if [[ "$DISABLE_STREAMING" == "1" ]]; then
                log_error "Received streaming response despite DISABLE_STREAMING=1. The API may not respect stream=false."
            fi
            log_warn "Detected streaming response (SSE). Note: Responses are buffered by this proxy."
        fi

        # Log response for debugging if enabled
        if [[ "$DEBUG_HTTP" == "1" ]]; then
            log_debug "=== RESPONSE HEADERS ==="
            while IFS= read -r line; do
                log_debug "  $line"
            done < "$headers_out"
            log_debug "=== RESPONSE BODY ==="
            if [[ "$response_size" -le 1000 ]]; then
                local body_content=$(cat "$temp_output")
                log_debug "  $body_content"
            else
                local body_preview=$(head -c 1000 "$temp_output")
                log_debug "  $body_preview"
                log_debug "  ... ($(($response_size - 1000)) more bytes)"
            fi
            log_debug "=== END RESPONSE ==="
        fi

        # Check if we should convert to fake streaming format
        # Auto-enable if client requested streaming but we disabled it
        local should_fake_stream="$FAKE_STREAMING"
        if [[ "$originally_streaming" == "true" ]] && [[ "$DISABLE_STREAMING" == "1" ]]; then
            should_fake_stream="1"
            log_debug "Auto-enabling fake streaming (client requested stream=true)"
        fi

        if [[ "$should_fake_stream" == "1" ]] && [[ "$content_type" == *"application/json"* ]]; then
            log_debug "Converting non-streaming JSON to SSE format"

            # Modify headers for SSE
            local modified_headers="$TEMP_DIR/modified-headers-$$-$RANDOM"
            grep -v -i "^content-type:" "$headers_out" | grep -v -i "^content-length:" > "$modified_headers"
            echo "content-type: text/event-stream; charset=utf-8" >> "$modified_headers"
            echo "transfer-encoding: chunked" >> "$modified_headers"
            echo "" >> "$modified_headers"

            # Debug: log modified headers if enabled
            if [[ "$DEBUG_HTTP" == "1" ]]; then
                log_debug "=== FAKE SSE HEADERS ==="
                while IFS= read -r line; do
                    log_debug "  $line"
                done < "$modified_headers"
            fi

            # Send modified headers
            cat "$modified_headers" 2>/dev/null || {
                log_error "Failed to send response headers (broken pipe)"
                rm -f "$temp_error" "$temp_output" "$headers_out" "$modified_headers" 2>/dev/null || true
                return
            }

            # Convert completion to streaming chunk format if jq is available
            local sse_json="$temp_output"
            if command -v jq &> /dev/null; then
                local role_chunk="$TEMP_DIR/role-chunk-$$-$RANDOM"
                local content_chunk="$TEMP_DIR/content-chunk-$$-$RANDOM"
                local final_chunk="$TEMP_DIR/final-chunk-$$-$RANDOM"

                # First chunk: role only (mimics OpenAI's first chunk)
                jq '{
                    id: .id,
                    object: "chat.completion.chunk",
                    created: .created,
                    model: .model,
                    system_fingerprint: ("fp_" + (.id // "unknown")),
                    choices: [.choices[] | {
                        index: .index,
                        delta: {
                            role: .message.role
                        },
                        logprobs: null,
                        finish_reason: null
                    }]
                }' "$temp_output" > "$role_chunk" 2>/dev/null

                # Second chunk: content only
                jq '{
                    id: .id,
                    object: "chat.completion.chunk",
                    created: .created,
                    model: .model,
                    system_fingerprint: ("fp_" + (.id // "unknown")),
                    choices: [.choices[] | {
                        index: .index,
                        delta: {
                            content: .message.content
                        },
                        logprobs: null,
                        finish_reason: null
                    }]
                }' "$temp_output" > "$content_chunk" 2>/dev/null

                # Final chunk: empty delta with finish_reason
                jq '{
                    id: .id,
                    object: "chat.completion.chunk",
                    created: .created,
                    model: .model,
                    system_fingerprint: ("fp_" + (.id // "unknown")),
                    choices: [.choices[] | {
                        index: .index,
                        delta: {},
                        logprobs: null,
                        finish_reason: .finish_reason
                    }]
                }' "$temp_output" > "$final_chunk" 2>/dev/null

                log_debug "Converted chat.completion to chat.completion.chunk format (3 chunks)"
            fi

            # Prepare SSE body with three chunks (role + content + finish)
            # Important: Each chunk must be a SINGLE line (compact JSON), not pretty-printed
            local sse_body="$TEMP_DIR/sse-body-$$-$RANDOM"
            {
                # First chunk with role only (compact JSON on single line)
                echo -n "data: "
                jq -c '.' "$role_chunk"
                echo ""
                echo ""
                # Second chunk with content (compact JSON on single line)
                echo -n "data: "
                jq -c '.' "$content_chunk"
                echo ""
                echo ""
                # Third chunk with finish_reason (compact JSON on single line)
                echo -n "data: "
                jq -c '.' "$final_chunk"
                echo ""
                echo ""
                # Done marker
                echo "data: [DONE]"
                echo ""
            } > "$sse_body"

            # Debug: log SSE body if enabled
            if [[ "$DEBUG_HTTP" == "1" ]]; then
                log_debug "=== FAKE SSE BODY ==="
                local sse_size=$(wc -c < "$sse_body")
                log_debug "  SSE body size: $sse_size bytes"
                if [[ "$sse_size" -le 1500 ]]; then
                    while IFS= read -r line; do
                        log_debug "  $line"
                    done < "$sse_body"
                else
                    head -c 1500 "$sse_body" | while IFS= read -r line; do
                        log_debug "  $line"
                    done
                    log_debug "  ... ($((sse_size - 1500)) more bytes)"
                fi
            fi

            # Send SSE body
            cat "$sse_body" 2>/dev/null || {
                log_error "Failed to send response body (broken pipe)"
                rm -f "$temp_error" "$temp_output" "$headers_out" "$modified_headers" "$sse_body" 2>/dev/null || true
                return
            }

            rm -f "$modified_headers" "$sse_body" "$role_chunk" "$content_chunk" "$final_chunk" 2>/dev/null || true
            log_debug "Response sent as fake SSE stream"
        else
            # Forward the response headers first
            cat "$headers_out" 2>/dev/null || {
                log_error "Failed to send response headers (broken pipe)"
                rm -f "$temp_error" "$temp_output" "$headers_out" 2>/dev/null || true
                return
            }

            # Then forward the body
            cat "$temp_output" 2>/dev/null || {
                log_error "Failed to send response body (broken pipe)"
                rm -f "$temp_error" "$temp_output" "$headers_out" 2>/dev/null || true
                return
            }

            log_debug "Response sent to client (headers + body: $response_size bytes)"
        fi
    else
        local curl_exit_code=$?
        local curl_error=$(cat "$temp_error" 2>/dev/null || echo "Unknown error")
        log_error "Failed to connect to target API (curl exit code: $curl_exit_code)"
        log_debug "Curl error output: $curl_error"

        # Try to send error response (ignore if pipe is broken)
        {
            echo -e "HTTP/1.1 502 Bad Gateway\r"
            echo -e "Content-Type: application/json\r"
            echo -e "\r"
            echo -e '{"error":"Failed to connect to target API"}\r'
        } 2>/dev/null || true
    fi

    # Cleanup temp files
    rm -f "$temp_error" "$temp_output" "$headers_out" 2>/dev/null || true
}

# Check dependencies
check_dependencies() {
    local missing=()

    command -v socat &>/dev/null || missing+=("socat")
    command -v curl &>/dev/null || missing+=("curl")
    command -v jq &>/dev/null || missing+=("jq")

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required dependencies: ${missing[*]}"
        log_info "Please install them:"
        log_info "  macOS: brew install ${missing[*]}"
        log_info "  Ubuntu/Debian: sudo apt-get install ${missing[*]}"
        exit 1
    fi
}

main() {
    check_dependencies

    log_success "Starting OpenAI API Proxy server (Bash Edition)..."
    log_info "Proxy server: ${COLOR_GREEN}http://0.0.0.0:$PORT${COLOR_RESET}"

    if [[ "$DISABLE_STREAMING" == "1" ]]; then
        log_info "Stream disabling: ${COLOR_GREEN}ENABLED${COLOR_RESET} (will set stream=false in requests)"
        log_info "Fake streaming: ${COLOR_GREEN}AUTO${COLOR_RESET} (will convert to SSE format when client requests streaming)"
        if [[ "$FAKE_STREAMING" == "1" ]]; then
            log_warn "FAKE_STREAMING=1 is set (will force SSE format for all responses)"
        fi
    else
        log_warn "Stream disabling: ${COLOR_RED}DISABLED${COLOR_RESET} (streaming responses will be buffered)"
        log_info "Note: All responses are buffered. Set DISABLE_STREAMING=1 to force non-streaming mode."
    fi

    if [[ "$DEBUG_HTTP" == "1" ]]; then
        log_warn "HTTP Debug mode enabled - full request/response will be logged"
    fi

    echo ""
    log_info "Usage examples:"
    echo "  Basic routing:"
    echo "    http://localhost:$PORT/api.openai.com/v1/chat/completions"
    echo "    http://localhost:$PORT/localhost:11434/v1/chat/completions"
    echo ""
    echo "  With model override:"
    echo "    http://localhost:$PORT/model:gpt-4o/api.openai.com/v1/chat/completions"
    echo ""
    echo "  With API key override:"
    echo "    http://localhost:$PORT/apikey:sk-abc123/api.openai.com/v1/chat/completions"
    echo ""
    echo "  Combine model and API key overrides:"
    echo "    http://localhost:$PORT/apikey:sk-abc/model:gpt-4o/api.openai.com/v1/chat/completions"
    echo ""
    log_warn "Press ${COLOR_YELLOW}Ctrl+C${COLOR_RESET} to stop"
    echo ""

    # Start the server using socat in background
    # Set longer timeouts for streaming responses
    socat -T 120 TCP-LISTEN:$PORT,reuseaddr,fork SYSTEM:"bash $0 --handle-request" 2>&1 | \
        grep -v "exited with status" &
    SERVER_PID=$!

    log_success "Server started (PID: $SERVER_PID)"

    # Wait for the server process
    wait "$SERVER_PID"
}

# Handle request mode (called by socat)
if [[ "${1:-}" == "--handle-request" ]]; then
    handle_request
else
    main
fi
