"""Keep main multimodal while the text engine has no vision encoder."""

import sys

import aiohttp
from aiohttp import web


def has_image(body):
    for message in body.get("messages", []):
        parts = message.get("content")
        if isinstance(parts, list) and any(
            isinstance(part, dict) and part.get("type") in ("image_url", "input_image")
            for part in parts
        ):
            return True
    return False


def application(vision_port, text_port=8093):
    async def forward(request):
        try:
            body = await request.json()
            vision = has_image(body)
        except (ValueError, TypeError, AttributeError):
            raise web.HTTPBadRequest(text="Invalid chat request") from None
        port = vision_port if vision else text_port
        body["model"] = "nano" if vision else "main"
        url = f"http://127.0.0.1:{port}{request.path}"
        timeout = aiohttp.ClientTimeout(total=None, sock_connect=5, sock_read=600)
        async with aiohttp.ClientSession(timeout=timeout) as client:
            try:
                upstream = await client.post(url, json=body, allow_redirects=False)
            except aiohttp.ClientError:
                raise web.HTTPBadGateway(text="Local model unavailable") from None
            async with upstream:
                response = web.StreamResponse(
                    status=upstream.status,
                    headers={"Content-Type": upstream.headers.get("Content-Type", "application/json")},
                )
                await response.prepare(request)
                async for chunk in upstream.content.iter_any():
                    await response.write(chunk)
                return response

    app = web.Application(client_max_size=128 * 1024 * 1024)
    app.router.add_post("/v1/chat/completions", forward)
    app.router.add_post("/v1/completions", forward)
    return app


if __name__ == "__main__":
    web.run_app(application(int(sys.argv[1])), host="127.0.0.1", port=8094,
                handler_cancellation=True, access_log=None)
