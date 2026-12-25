import asyncio
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread

from mcp import ClientSession, StdioServerParameters, stdio_client


class Fixture(BaseHTTPRequestHandler):
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert req["method"] == "tools/call"
        assert req["params"]["name"] == "auto_recall"
        args = req["params"]["arguments"]
        assert set(args) == {"message"}
        calls.append(args["message"])
        hit = {"type": "item", "date": "2026-01-01", "content": "a" * 900, "tags": ["private"]}
        value = {"hits": [hit] * 8} if args["message"] == "sample" else {"error": "private"}
        self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps({"result": {"structuredContent": value}}).encode())


async def check():
    params = StdioServerParameters(command=sys.executable, args=["-I", sys.argv[1], endpoint])
    async with stdio_client(params) as streams, ClientSession(*streams) as session:
        await session.initialize()
        listing = await session.list_tools()
        assert [t.name for t in listing.tools] == ["recall"]
        assert listing.tools[0].annotations.read_only_hint
        reply = await session.call_tool("recall", {"query": "sample"})
        assert reply.structured_content is not None, str(reply)[:300]
        hits = reply.structured_content["hits"]
        assert len(hits) == 5 and len(hits[0]["content"]) == 800
        assert "private" not in str(reply)
        for name, query in [("remember", "write"), ("recall", " "), ("recall", "failure")]:
            reply = await session.call_tool(name, {"query": query})
            assert reply.is_error and "private" not in str(reply)
        assert calls == ["sample", "failure"]


calls = []
with HTTPServer(("127.0.0.1", 0), Fixture) as fixture:
    endpoint = f"http://127.0.0.1:{fixture.server_port}/mcp"
    Thread(target=fixture.serve_forever, daemon=True).start()
    asyncio.run(check())
