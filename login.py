# -*- coding: utf-8 -*-
"""
南方电网（南网）统一登录 —— 单文件函数版（由 export-defects-gen-alerts 改造）

登录分两段：
  第一段（本函数）：取 lck → 拉取验证码并 OCR → RSA 加密口令 → authExecute 拿 loginToken
  第二段（浏览器） ：用返回的 url 打开完成 SSO，即可取得业务 cookie

用法：
    result = login(domain, username, password)
    成功: {"status": True,  "url": "https://<domain>/idp/authCenter/authnEngine?loginToken=xxx"}
    失败: {"status": False, "message": "错误原因"}   # 域名不可达 / 账号密码、验证码错误等

域名相关预定义参数（auth_chain_code / entity_id）在 DOMAIN_AUTH_CONFIG 按域名注册，未登记的域名登录会直接报错。

依赖：requests、pycryptodome
"""
import base64
import re
import textwrap
import time
import urllib3
from typing import Optional
from urllib.parse import parse_qs, quote, urlparse

import requests
from Crypto.Cipher import PKCS1_v1_5
from Crypto.PublicKey import RSA

urllib3.disable_warnings()

# ============ 域名 → 认证参数（登录域名必须在此登记，未登记会报错） ============
# auth_chain_code: verifyCodeIsNeed.chainCode / authExecute.authChainCode
# entity_id      : authExecute.entityId / authenticate.client_id
# business_origin: 可选，业务分离部署时指定，默认与登录域同源
DOMAIN_AUTH_CONFIG = {
    "10.10.21.133": {"auth_chain_code": "yongmi", "entity_id": "pgpas"},
    "10.111.3.68": {"auth_chain_code": "yongmi", "entity_id": "im"},
    # 新域名在此追加，例如：
    # "https://auth.xxx.csg.cn": {"auth_chain_code": "...", "entity_id": "..."},
}

# ============ 其他配置 ============
SPA_HOME_PATH = "/gmp/static/gmpweb/index.html"      # 业务首页路径，取 lck 时作 redirect_uri
OCR_API_URL = "http://10.9.81.76:18801/ocr"          # 验证码 OCR 服务
MAX_RETRY = 10                                         # 登录/验证码识别失败最大重试次数

_JSON_HEADERS = {"Accept": "application/json, text/plain, */*",
                 "Content-Type": "application/json;charset=UTF-8"}
_TIMEOUT = (5, 30)
_GATEWAY = "/am-gateway/szsfyfwglpt/am-authn-service/authn"


# ============ 内部工具 ============
def _ok(url: str) -> dict:
    return {"status": True, "url": url}


def _fail(message: str) -> dict:
    return {"status": False, "message": message}


# 主机名格式（DNS 域名，单标签或多级，不含端口；各标签 1-63 位，总长 <=253）
_HOST_RE = re.compile(
    r"^(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*"
    r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$"
)


def _valid_host(host: str) -> bool:
    """校验主机名：合法 DNS 域名或合法 IPv4"""
    if not host or len(host) > 253 or not _HOST_RE.match(host):
        return False
    # 纯数字加点的主机名必须是合法 IPv4（每段 0-255）
    if all(c.isdigit() or c == "." for c in host):
        parts = host.split(".")
        if len(parts) != 4 or any(not p.isdigit() or int(p) > 255 for p in parts):
            return False
    return True


def _base_url(domain: str) -> str:
    """校验并归一化登录域名：host[:port]（可带 http/https），无协议头默认 https"""
    s = (domain or "").strip()
    if not s:
        raise ValueError("domain 不能为空")
    scheme = "https"
    if "://" in s:
        scheme, _, s = s.partition("://")
        scheme = scheme.lower()
        if scheme not in ("http", "https"):
            raise ValueError(f"不支持的协议: {scheme!r}，仅支持 http/https")
    s = s.rstrip("/")
    authority = s.split("/", 1)[0]
    if authority != s:
        raise ValueError(f"domain 不应包含路径: {s!r}")
    host, _, port = authority.partition(":")
    if _:  # 带端口
        if authority.count(":") != 1:
            raise ValueError("暂不支持 IPv6 地址")
        if not port.isdigit() or not 0 < int(port) <= 65535:
            raise ValueError(f"端口非法: {port!r}")
    if not _valid_host(host):
        raise ValueError(f"域名格式不合法: {domain!r}")
    return f"{scheme}://{authority}"


def _host_of(domain: str) -> str:
    """取 host（含端口），小写去尾斜杠，用于匹配 DOMAIN_AUTH_CONFIG"""
    s = domain.split("://", 1)[1] if "://" in domain else domain
    return s.rstrip("/").lower()


def _strip_port(host: str) -> str:
    """去掉末尾 :端口（仅处理 host:port 形态）"""
    if host.count(":") == 1 and host.rsplit(":", 1)[1].isdigit():
        return host.rsplit(":", 1)[0]
    return host


def _domain_config(base_url: str) -> dict:
    """按域名查 DOMAIN_AUTH_CONFIG（host:port 优先，其次纯主机名），未登记抛错"""
    hostport, hostname = _host_of(base_url), _strip_port(_host_of(base_url))
    conf, found = None, False
    for k, v in DOMAIN_AUTH_CONFIG.items():
        if _host_of(k) == hostport:
            conf, found = v, True
            break
    if not found:
        hits = [v for k, v in DOMAIN_AUTH_CONFIG.items() if _strip_port(_host_of(k)) == hostname]
        if len(hits) == 1:
            conf, found = hits[0], True
    if not found:
        registered = ", ".join(_host_of(k) for k in DOMAIN_AUTH_CONFIG) or "（空）"
        raise ValueError(
            f"域名 {base_url} 未登记认证参数，请在 DOMAIN_AUTH_CONFIG 中追加；"
            f"当前已登记域名: {registered}")
    missing = [k for k in ("auth_chain_code", "entity_id") if k not in conf]
    if missing:
        raise ValueError(f"域名 {hostname} 的配置缺少字段 {missing}，请在 DOMAIN_AUTH_CONFIG 中补全")
    return {
        "chain_code": conf["auth_chain_code"],
        "entity_id": conf["entity_id"],
        "business_origin": conf.get("business_origin"),
    }


def _rsa_encrypt(public_key: str, value: str) -> str:
    """RSA PKCS1_v1_5 加密（公钥为服务端下发的裸 base64 DER，包 PEM 头尾后加密）"""
    pem = ("-----BEGIN PUBLIC KEY-----\n"
           + textwrap.fill(public_key, 64)
           + "\n-----END PUBLIC KEY-----")
    cipher = PKCS1_v1_5.new(RSA.import_key(pem))
    return base64.b64encode(cipher.encrypt(value.encode("utf-8"))).decode()


def _find_lck(session: requests.Session, base: str, cfg: dict) -> str:
    """访问 IDP 认证入口跟随跳转，从跳转链 fragment/query 中取 lck"""
    origin = cfg.get("business_origin") or base
    url = (base + "/idp/authCenter/authenticate"
           + "?response_type=code&state=1&redirect_uri=" + quote(origin + SPA_HOME_PATH, safe="")
           + "&client_id=" + cfg["entity_id"])
    resp = session.get(url, allow_redirects=True, verify=False, timeout=_TIMEOUT)
    resp.raise_for_status()
    for hop in list(resp.history) + [resp]:
        parsed = urlparse(hop.url)
        for part in (parsed.fragment, parsed.query):
            lck = parse_qs(part.split("?", 1)[1] if "?" in part else part).get("lck", [""])[0]
            if lck:
                return lck
    raise RuntimeError("未获取到 lck")


def _fetch_captcha(session: requests.Session, base: str,
                   username: str, lck: str, cfg: dict) -> bytes:
    """请求验证码图片并解码返回（需与登录同会话、同 lck）"""
    payload = {"lang": "zh_CN", "loginName": username,
               "chainCode": cfg["chain_code"], "authModuleCode": "userAndPwd", "lck": lck}
    resp = session.post(base + _GATEWAY + "/verifyCodeIsNeed",
                        headers=_JSON_HEADERS, json=payload, verify=False, timeout=_TIMEOUT)
    resp.raise_for_status()
    pic = resp.json().get("pic", "")
    if not pic:
        raise RuntimeError("未返回验证码图片")
    return base64.b64decode(pic.split(",", 1)[1] if "," in pic else pic)


def _ocr(ocr_api_url: str, image: bytes) -> str:
    """OCR 识别验证码，返回识别文本"""
    resp = requests.post(ocr_api_url, json={"image_base64": base64.b64encode(image).decode()},
                         timeout=_TIMEOUT)
    resp.raise_for_status()
    data = resp.json()
    if data.get("code") != 0:
        raise RuntimeError(f"OCR 识别失败: {data}")
    code = str(data.get("result", "")).strip()
    if not code:
        raise RuntimeError("OCR 未识别出验证码")
    return code


def _auth(session: requests.Session, base: str, username: str, password: str,
          verify_code: str, lck: str, cfg: dict) -> str:
    """账号密码认证，成功返回 loginToken，失败返回空串"""
    resp = session.get(base + _GATEWAY + "/getJsPublicKey",
                       headers=_JSON_HEADERS, verify=False, timeout=_TIMEOUT)
    resp.raise_for_status()
    if not resp.text.strip():
        raise RuntimeError("未获取到 RSA 公钥")
    payload = {
        "authModuleCode": "userAndPwd",
        "authChainCode": cfg["chain_code"],
        "entityId": cfg["entity_id"],
        "requestType": "chain_type",
        "lck": lck,
        "authPara": {"loginName": username,
                     "password": _rsa_encrypt(resp.text.strip(), password),
                     "verifyCode": verify_code},
    }
    resp = session.post(base + _GATEWAY + "/authExecute", params={"lang": "zh_CN"},
                        headers=_JSON_HEADERS, json=payload, verify=False, timeout=_TIMEOUT)
    resp.raise_for_status()
    data = resp.json()
    return data.get("loginToken", "") if data.get("status") == 200 else ""


# ============ 对外入口 ============
def login(domain: str, username: str, password: str) -> dict:
    """
    登录南网，返回 dict，不抛异常：
      成功: {"status": True,  "url": "<域名>/idp/authCenter/authnEngine?loginToken=xxx"}
      失败: {"status": False, "message": "错误原因"}
    失败自动按配置 MAX_RETRY 重试。
    """
    try:
        base = _base_url(domain)
        cfg = _domain_config(base)
    except Exception as e:  # noqa: BLE001
        return _fail(f"登录失败: {e}")

    session = requests.Session()
    last_err = None
    for attempt in range(1, MAX_RETRY + 1):
        try:
            lck = _find_lck(session, base, cfg)
            captcha = _fetch_captcha(session, base, username, lck, cfg)
            verify_code = _ocr(OCR_API_URL, captcha)
            token = _auth(session, base, username, password, verify_code, lck, cfg)
        except Exception as e:  # noqa: BLE001
            last_err = e
        else:
            if token:
                return _ok(base + "/idp/authCenter/authnEngine?loginToken=" + token)
            last_err = RuntimeError(f"验证码识别错误: {verify_code!r}")
        if attempt < MAX_RETRY:
            time.sleep(0.5)
    return _fail(f"登录失败（已重试 {MAX_RETRY} 次）: {last_err}")
