"""Provider configuration and model routing, shared by the three roles."""

import json
import os
from pathlib import Path

from agentscope.credential import DeepSeekCredential, MoonshotCredential, OpenAICredential, ZhipuCredential
from agentscope.formatter import (
    DeepSeekChatFormatter, MoonshotChatFormatter, OpenAIChatFormatter, OpenAIResponseFormatter, ZhipuChatFormatter,
)
from agentscope.model import (
    DeepSeekChatModel, MoonshotChatModel, OpenAIChatModel, OpenAIResponseModel, ZhipuChatModel,
)

MODELS = json.loads((Path(__file__).resolve().parents[1] / "models.json").read_text(encoding="utf-8"))
# Credentials are never sent to a URL supplied by a chat message or the client.
PROVIDERS = {
    "deepseek": ("DeepSeek", "https://api.deepseek.com", DeepSeekCredential,
                 DeepSeekChatModel, DeepSeekChatFormatter, "DEEPSEEK_API_KEY"),
    "moonshot": ("Moonshot", "https://api.moonshot.cn/v1", MoonshotCredential,
                 MoonshotChatModel, MoonshotChatFormatter, "MOONSHOT_API_KEY"),
    "glm": ("智谱 GLM", "https://open.bigmodel.cn/api/paas/v4", ZhipuCredential,
            ZhipuChatModel, ZhipuChatFormatter, "ZHIPU_API_KEY"),
    "openai": ("OpenAI", "https://api.openai.com/v1", OpenAICredential,
               OpenAIChatModel, OpenAIChatFormatter, "OPENAI_API_KEY"),
}


class AntActResponseModel(OpenAIResponseModel):
    """Keep Responses history local and dispatch one validated tool at a time."""

    async def __call__(self, messages, tools=None, tool_choice=None, **kwargs):
        # AgentScope 2.0.13 exposes these as call options, not model parameters.
        kwargs["store"] = False
        if tools:
            kwargs["parallel_tool_calls"] = False
            # Preserve optional arguments and Python defaults on AntAct tools.
            tools = [dict(tool, function=dict(tool["function"], strict=False)) for tool in tools]
        return await super().__call__(messages, tools, tool_choice, **kwargs)


def remote_key(provider):
    variable = PROVIDERS[provider][-1]
    key = os.getenv(variable)
    if not key:
        path = Path.home() / f".config/antact/{provider}.env"
        if path.is_symlink() or path.stat().st_mode & 0o077 or path.stat().st_uid != os.getuid():
            raise ValueError("config permissions")
        name, _, key = path.read_text().strip().partition("=")
        if name != variable or not key or "\n" in key:
            raise ValueError("config")
    return key


def make_model(key=None, provider="deepseek", model_id=None):
    if provider not in PROVIDERS:
        raise ValueError("unsupported provider")
    choices = MODELS[provider]
    if model_id is None:
        model_id = choices[0]["id"]
    choice = next((item for item in choices if item["id"] == model_id), None)
    if not choice:
        raise ValueError("unsupported model for provider")
    if key is None:
        key = remote_key(provider)
    if not isinstance(key, str) or not key.strip():
        raise ValueError("missing key")
    _, base_url, credential, model, formatter, _ = PROVIDERS[provider]
    options = dict(max_tokens=2048, thinking_enable=False)
    timeout = 22.0
    if provider == "deepseek":
        options["temperature"] = 0
    elif provider == "moonshot":
        # K3 requires reasoning. Its output budget includes reasoning tokens.
        options = dict(max_tokens=8192, reasoning_effort="low")
        timeout = 60.0
    elif provider == "openai" and "responses_effort" in choice:
        model, formatter = AntActResponseModel, OpenAIResponseFormatter
        effort = choice["responses_effort"]
        options = dict(max_tokens=2048 if effort == "none" else 8192, reasoning_effort=effort)
        timeout = 60.0
    elif provider == "openai":
        if model_id == "gpt-4.1-mini":
            # Non-reasoning GPT models reject the reasoning_effort field.
            options.pop("thinking_enable")
        options["parallel_tool_calls"] = False
    return model(
        credential=credential(api_key=key.strip(), base_url=base_url),
        model=model_id,
        formatter=formatter(input_types=["text/plain", "image/jpeg"] if choice["vision"] else ["text/plain"]),
        parameters=model.Parameters(**options),
        stream=True,
        max_retries=0,
        client_kwargs={"timeout": timeout, "max_retries": 0},
    )


def local_models(config):
    """Resolve one client per provider/model pair. Never use ambient keys for a local request."""
    if config.get("op") != "configure":
        raise ValueError("missing configuration")
    if "roles" not in config:
        key = config.get("apiKey")
        if not isinstance(key, str) or not key.strip():
            raise ValueError("missing local key")
        main = make_model(key, config.get("provider", "deepseek"), config.get("model"))
        return main, main, main
    roles, keys = config["roles"], config.get("keys")
    if not isinstance(roles, dict) or not isinstance(keys, dict) or "main" not in roles:
        raise ValueError("invalid model roles")
    selected = {}
    for role, choice in roles.items():
        if role not in ("main", "child", "vision") or not isinstance(choice, dict):
            raise ValueError("invalid model role")
        provider, model_id = choice.get("provider"), choice.get("model")
        spec = next((m for m in MODELS.get(provider, []) if m["id"] == model_id), None)
        if spec is None or (role == "vision" and not spec["vision"]):
            raise ValueError("incompatible model for role")
        key = keys.get(provider)
        if not isinstance(key, str) or not key.strip():
            raise ValueError("missing local key")
        selected[role] = (provider, model_id)
    clients = {pair: make_model(keys[pair[0]], *pair) for pair in set(selected.values())}
    main = selected["main"]
    child = selected.get("child", main)
    return clients[main], clients[child], clients[selected.get("vision", child)]
