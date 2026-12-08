"""AI Control Plane for IBM MQ - proof-of-concept MCP server and engines.

Layout
------
connectors/   IR360 (inventory), read-only PCF adapter, Prometheus client
engines/      deterministic discovery, integrity, telemetry, transform,
              guardrails, emit (MQSC + Orcha), cutover, scoring, visualise
server.py     FastMCP server exposing the tools to IBM Bob / any MCP client
cli.py        terminal fallback that runs every demo act without an LLM
"""

__version__ = "0.1.0"
