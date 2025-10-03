# LLM Proxy

A zero-configuration OpenAI-compatible API proxy with intelligent routing and automatic parameter filtering.

## Overview

LLM Proxy acts as a universal adapter for OpenAI-compatible LLM endpoints. It automatically detects providers, filters incompatible parameters, handles authentication, and manages streaming responses - all without manual configuration.

**Just start it and go!** The proxy intelligently handles everything based on the target URL and model you're using.

## Why Use This?

### 🔧 Work Around App Limitations

Many AI applications only let you configure a base URL but don't support:
- Switching between providers (OpenAI, Azure, Anthropic, Ollama)
- Overriding the model selection
- Configuring custom API keys
- Handling provider-specific parameter incompatibilities

**With LLM Proxy, you embed everything in the URL:**

```bash
# App only has "API Base URL" field? No problem!

# Instead of: https://api.openai.com/v1
# Use this URL in your app:
http://localhost:8080/model:gpt-4o/api.openai.com/v1

# Or switch to local Ollama without reconfiguring the app:
http://localhost:8080/model:llama3/localhost:11434/v1

# Or use Azure with a different API key:
http://localhost:8080/apikey:your-key/model:gpt-4/your-azure-endpoint.openai.azure.com/v1
```

**Real-world examples:**
- **Continue.dev, Cursor, Cline** - Override model/provider without changing IDE settings
- **Open WebUI** - Switch between providers using URL instead of complex configs
- **Custom scripts** - Test different models by just changing the URL
- **Legacy apps** - Add modern LLM support to apps that only know OpenAI

### 🛡️ Automatic Compatibility

Different providers reject different parameters. The proxy automatically filters incompatible parameters, so you can use the same request body across all providers without getting errors.

### 🔄 Instant Provider Switching

Change providers, models, and API keys without restarting your application or modifying code:

```bash
# Morning: develop with local Ollama
BASE_URL="http://localhost:8080/localhost:11434/v1"

# Afternoon: test with OpenAI
BASE_URL="http://localhost:8080/apikey:sk-test/api.openai.com/v1"

# Production: deploy with Azure
BASE_URL="http://localhost:8080/model:gpt-4/azure.company.com/v1"
```

## Quick Start

```bash
# Make executable
chmod +x llmproxy.sh

# Start the proxy (default port 8080)
./llmproxy.sh

# Or specify a custom port
./llmproxy.sh 3000
```

That's it! No configuration files, no setup required.

## Usage

### Basic Routing

Simply embed the target hostname in the URL path:

```bash
# Route to OpenAI
curl http://localhost:8080/api.openai.com/v1/chat/completions \
  -H "Authorization: Bearer sk-..." \
  -H "Content-Type: application/json" \
  -d '{"model": "gpt-4", "messages": [{"role": "user", "content": "Hello!"}]}'

# Route to local Ollama
curl http://localhost:8080/localhost:11434/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{"model": "llama3", "messages": [{"role": "user", "content": "Hello!"}]}'
```

### Model Override

Override the model from the URL path (ignores model in request body):

```bash
curl http://localhost:8080/model:gpt-4o/api.openai.com/v1/chat/completions \
  -H "Authorization: Bearer sk-..." \
  -d '{"model": "ignored", "messages": [...]}'
```

### API Key Override

Provide API key in the URL instead of headers:

```bash
curl http://localhost:8080/apikey:sk-abc123/api.openai.com/v1/chat/completions \
  -d '{"model": "gpt-4", "messages": [...]}'
```

### Combined Overrides

Mix and match overrides as needed:

```bash
curl http://localhost:8080/apikey:sk-abc/model:gpt-4o/api.openai.com/v1/chat/completions \
  -d '{"messages": [...]}'
```

## Features

### 🔄 Automatic Provider Detection

Automatically detects and adapts to:
- **OpenAI** (api.openai.com)
- **Azure OpenAI** (*.openai.azure.com)
- **Anthropic** (api.anthropic.com)
- **Ollama** (localhost or custom hosts)
- Any OpenAI-compatible endpoint

### 🛡️ Smart Parameter Filtering

Automatically removes unsupported parameters to prevent API errors:

| Provider | Model | Filtered Parameters |
|----------|-------|---------------------|
| Azure | GPT-5 | `temperature`, `top_p`, `reasoning_effort` |
| Azure | GPT-4/3.5 | `reasoning_effort`, `parallel_tool_calls` |
| Anthropic | All | `reasoning_effort`, `parallel_tool_calls`, `logprobs`, `top_logprobs` |
| Ollama | All | `reasoning_effort`, `parallel_tool_calls`, `logprobs`, `top_logprobs` |

### 🔐 Multi-Provider Authentication

Automatically handles different authentication methods:
- **Bearer tokens** for OpenAI/Azure/Ollama
- **x-api-key** headers for Anthropic
- API key override via URL path

### 🌐 Protocol Detection

Automatically selects the right protocol:
- **HTTP** for localhost and 127.0.0.1
- **HTTPS** for all remote hosts

### 📡 Streaming Support

- **Default behavior**: Disables streaming (sets `stream=false`) to avoid buffering issues
- **Automatic conversion**: When clients request streaming, responses are automatically converted to SSE format
- Works transparently with clients that expect streaming responses

## Environment Variables

All environment variables are **optional** - the defaults work for most use cases:

| Variable | Default | Description |
|----------|---------|-------------|
| `PORT` | `8080` | Server port |
| `DEBUG_HTTP` | `0` | Set to `1` to log full HTTP request/response for troubleshooting |
| `DISABLE_STREAMING` | `1` | Force `stream=false` in requests (recommended) |
| `FAKE_STREAMING` | `0` | Convert JSON responses to SSE format (auto-enables when client requests streaming) |

### Examples

```bash
# Run on custom port
./llmproxy.sh 9000

# Enable debug logging
DEBUG_HTTP=1 ./llmproxy.sh

# Allow true streaming (not recommended - responses will be buffered)
DISABLE_STREAMING=0 ./llmproxy.sh
```

## Requirements

The script automatically checks for required dependencies on startup:

- **socat** - HTTP server
- **curl** - HTTP client
- **jq** - JSON processing

### Installation

**macOS:**
```bash
brew install socat curl jq
```

**Ubuntu/Debian:**
```bash
sudo apt-get install socat curl jq
```

## Use Cases

### 1. Unified API Gateway

Use a single endpoint for multiple LLM providers:

```bash
# Development: use local Ollama
export API_URL="http://localhost:8080/localhost:11434/v1"

# Production: switch to OpenAI
export API_URL="http://localhost:8080/api.openai.com/v1"
```

### 2. Parameter Compatibility Layer

Avoid API errors when switching between providers:

```python
# This works with all providers via the proxy
# (incompatible params are automatically filtered)
response = openai.chat.completions.create(
    model="gpt-4",
    messages=[...],
    reasoning_effort="high",  # Filtered for Azure GPT-4
    parallel_tool_calls=True,  # Filtered for Anthropic
)
```

### 3. Quick Model Testing

Test different models without changing your code:

```bash
# Test with GPT-4
curl http://localhost:8080/model:gpt-4/api.openai.com/v1/chat/completions ...

# Test with Claude
curl http://localhost:8080/model:claude-3/api.anthropic.com/v1/chat/completions ...

# Test with local Ollama
curl http://localhost:8080/model:llama3/localhost:11434/v1/chat/completions ...
```

### 4. API Key Rotation

Easily switch between API keys without modifying application code:

```bash
# Use key A
curl http://localhost:8080/apikey:sk-keyA/api.openai.com/v1/chat/completions ...

# Use key B
curl http://localhost:8080/apikey:sk-keyB/api.openai.com/v1/chat/completions ...
```

## Limitations

- **Buffered responses**: All responses are buffered in memory before being sent to the client. This is a limitation of the bash implementation.
- **Single-threaded**: The proxy handles one request at a time per connection (socat forks for concurrent connections).
- **No request validation**: The proxy forwards requests as-is (except for parameter filtering).

## Troubleshooting

### Port Already in Use

If you see "Address already in use":

```bash
# Find the process using the port
lsof -i :8080

# Kill it
kill <PID>

# Or use a different port
./llmproxy.sh 9000
```

### Enable Debug Logging

See exactly what's being sent and received:

```bash
DEBUG_HTTP=1 ./llmproxy.sh
```

This will log:
- Full HTTP request (method, path, headers, body)
- Full HTTP response (status, headers, body)
- All proxy decisions (provider detection, parameter filtering, etc.)

### Dependencies Missing

The script will automatically detect missing dependencies on startup and provide installation instructions.

## How It Works

1. **Request arrives** at the proxy with embedded target hostname
2. **Path parsing** extracts hostname, API path, and optional overrides (model/apikey)
3. **Provider detection** analyzes the target URL and model name
4. **Parameter filtering** removes unsupported parameters based on provider/model
5. **Authentication handling** applies correct auth method for the provider
6. **Request forwarding** sends modified request to target API
7. **Response processing** handles streaming conversion if needed
8. **Response forwarding** sends response back to client

All of this happens automatically with zero configuration!

## License

This is a standalone utility script. Use freely for any purpose.

## Contributing

This is a simple bash script - feel free to fork and modify for your needs!
