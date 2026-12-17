"""Reading `lark-cli auth status`, whose JSON layout differs between lark-cli versions."""


def lark_user_status(status: dict) -> dict:
    """`lark-cli auth status` 1.0.9x nests the login under identities.user (openId, not userOpenId); older versions
    put userName/scope/refreshExpiresAt at the top level. Returns the flat shape either way."""
    user = (status.get("identities") or {}).get("user")
    if not isinstance(user, dict):
        return status
    flat = {**status, **user}
    if user.get("openId") and not flat.get("userOpenId"):
        flat["userOpenId"] = user["openId"]
    return flat
