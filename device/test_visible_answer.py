import json
import unittest

import httpx

from device.execution import MAX_REPLY, ExecutionError, VisibleAnswer, read_chat


class PublicReplyTests(unittest.IsolatedAsyncioTestCase):
    async def test_fragmented_outline_and_content_only(self):
        events = [
            {"choices": [{"delta": {"role": "assistant", "reasoning_content": "private"}}]},
            {"choices": [{"delta": {"content": "<out"}}]},
            {"choices": [{"delta": {"content": "line>Compare prices.</outline>"}}]},
            {"choices": [{"delta": {"content": "\nAnswer "}}]},
            {"choices": [{"delta": {"content": "one"}}]},
            {"choices": [{"delta": {}, "finish_reason": "stop"}]},
            {"choices": [], "usage": {"total_tokens": 12}},
        ]
        response = httpx.Response(
            200,
            headers={"Content-Type": "text/event-stream; charset=utf-8"},
            text="".join(f"data: {json.dumps(event)}\n\n" for event in events) + "data: [DONE]\n\n",
        )
        steps, updates = [], []
        answer = await read_chat(response, updates.append, lambda *args: steps.append(args))
        self.assertEqual(answer, ("Answer one", 12))
        self.assertEqual(steps, [("approach", "Compare prices.")])
        self.assertEqual(updates, ["\nAnswer ", "\nAnswer one"])

    async def test_json_compatibility_and_literal_tags(self):
        response = httpx.Response(
            200, json={"choices": [{"message": {"content": "Example: <outline>literal</outline>"}}]}
        )
        self.assertEqual(await read_chat(response), ("Example: <outline>literal</outline>", None))

    async def test_interrupted_and_failed_streams_never_report_success(self):
        message = 'data: {"choices":[{"delta":{"content":"partial"}}]}\n\n'
        for tail in ["", 'data: {"error":{"message":"internal"}}\n\ndata: [DONE]\n\n']:
            response = httpx.Response(
                200, text=message + tail, headers={"Content-Type": "text/event-stream"}
            )
            with self.assertRaisesRegex(ExecutionError, "^gateway_failed$"):
                await read_chat(response)
        with self.assertRaisesRegex(ExecutionError, "output_limit"):
            VisibleAnswer(None, None).feed({"choices": [{"delta": {"content": "a" * (MAX_REPLY + 1)}}]})

    async def test_hidden_only_is_not_an_answer(self):
        response = httpx.Response(200, json={"choices": [{"message": {"reasoning_content": "private"}}]})
        with self.assertRaisesRegex(ExecutionError, "empty_reply"):
            await read_chat(response)
