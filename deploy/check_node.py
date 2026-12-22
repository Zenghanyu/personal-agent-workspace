"""Check the local Workspace HTTPS listener without using any phone credentials."""

import http.client
import ssl
import time
from pathlib import Path

from device.config import Settings
from device.identity import existing_certificate


def check(home: Path, wait: float = 15):
    try:
        config = Settings.load(home)
        existing_certificate(home, config)
        context = ssl.create_default_context(cafile=str(home / "identity.pem"))
    except (ValueError, OSError):
        raise SystemExit("无法核对本地节点配置和证书，请确认使用了原节点目录。") from None
    deadline = time.monotonic() + wait
    while True:
        connection = http.client.HTTPSConnection(
            config.address, config.port, context=context, timeout=2
        )
        try:
            connection.request("GET", "/api/status")
            status = connection.getresponse().status
            if status != 401:
                raise SystemExit(f"未配对请求返回 HTTP {status}，请检查节点版本和访问控制。")
            print("节点证书符合本机配置，未配对的请求已被拒绝。")
            return
        except ssl.SSLError:
            raise SystemExit("节点 TLS 校验失败，请核对原身份和监听端口。") from None
        except (OSError, http.client.HTTPException):
            if time.monotonic() >= deadline:
                raise SystemExit("节点未就绪，请检查 paw.service 日志和 Tailscale 连接。") from None
            time.sleep(0.3)
        finally:
            connection.close()


if __name__ == "__main__":
    check(Path.home() / ".paw")
