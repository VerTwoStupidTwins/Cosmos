"""Exercise the same Qwen4 argument parser for complete and streamed replies."""

import json

from frontend import OutputParser, use_family


def check(raw, expected):
    tool = {
        "name": "run_tests",
        "parameters": {"properties": {"verbose": {"type": "boolean"}, "path": {"type": "string"}}},
    }
    body = (
        "<tool_call>\n<function=run_tests>\n<parameter=path>\nFalse\n</parameter>\n"
        f"<parameter=verbose>\n{raw}\n</parameter>\n</function>\n</tool_call>"
    )
    for stream in (False, True):
        parser = OutputParser(thinking=False, tools=[tool], stream_tools=stream)
        events = [event for chunk in (body if stream else [body]) for event in parser.feed(chunk)]
        events.extend(parser.finish())
        if stream:
            args = json.loads("".join(event.text for event in events if event.kind == "tool_args"))
        else:
            (args,) = (event.call.arguments for event in events if event.kind == "tool_call")
        assert args == {"path": "False", "verbose": expected}, (raw, stream, args)
        assert type(args["verbose"]) is type(expected)


use_family("qwen4")
for literal in ("True", "true", '"True"'):
    check(literal, True)
for literal in ("False", "false", '"False"'):
    check(literal, False)
check("yes", "yes")
check("1", 1)
