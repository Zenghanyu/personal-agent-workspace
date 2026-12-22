"""Local operator commands for the PAW node."""

import argparse
import json
import os
import sys
from pathlib import Path

import qrcode
import uvicorn

from .access import capabilities
from .api import create_app
from .config import PushSettings, Settings, tailnet_ip
from .identity import Store, certificate


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(prog="python -m device")
    parser.add_argument("--home", type=Path, default=Path.home() / ".paw")
    commands = parser.add_subparsers(required=True, dest="action")
    init = commands.add_parser("init")
    init.add_argument("--role", choices=["primary", "secondary", "host"], required=True)
    init.add_argument("--name", required=True)
    init.add_argument("--port", type=int, default=17443)
    network = init.add_mutually_exclusive_group()
    network.add_argument("--loopback", action="store_true", help="Development on this device only")
    network.add_argument(
        "--via-host",
        metavar="TAILNET_IP",
        help="Listen on loopback, advertise the address of a private TCP relay on your VPS",
    )
    init.add_argument("--terminal", action="store_true")
    screen = init.add_mutually_exclusive_group()
    screen.add_argument(
        "--windows-screen",
        action="store_true",
        help="Ask for local consent before each Windows screen stream",
    )
    screen.add_argument(
        "--capture", type=Path, help="Path to the local WorkspaceCapture executable (macOS only)"
    )
    init.add_argument("--resume", action="store_true")
    init.add_argument("--project", type=Path, action="append", default=[])
    init.add_argument("--gateway", type=Path, help="Path to a local OpenClaw configuration")
    commands.add_parser("serve")
    commands.add_parser("clients")
    desktop = commands.add_parser("skydive", help="Configure the optional attended Mac helper")
    desktop.add_argument("operation", choices=["enable", "disable", "status"])
    desktop.add_argument("--helper", type=Path)
    models = commands.add_parser("models", help="Allow chat model overrides for the Workspace assistant")
    models.add_argument("operation", choices=["list", "allow", "remove"])
    models.add_argument(
        "model", nargs="?", choices=["deepseek/deepseek-flash", "deepseek/deepseek-v4-pro"]
    )
    monitor = commands.add_parser("monitor", help="Configure read-only device diagnostics")
    monitor.add_argument(
        "operation",
        choices=["enable", "disable", "list", "service", "user-service", "container", "log", "remove"],
    )
    monitor.add_argument("label", nargs="?")
    monitor.add_argument("source", nargs="?")
    peer = commands.add_parser("cache", help="Manage allowed temporary-copy destinations")
    peer.add_argument("operation", choices=["identity", "trust", "list", "forget"])
    peer.add_argument("device", nargs="?")
    board = commands.add_parser(
        "coordinator", help="Manage the pinned VPS that coordinates tasks already approved on iPhone"
    )
    board.add_argument("operation", choices=["identity", "trust", "list", "forget"])
    board.add_argument("device", nargs="?")
    bark = commands.add_parser(
        "bark", help="Allow a paired iPhone to register the optional Bark transport"
    )
    bark.add_argument("operation", choices=["enable", "disable", "status"])
    push = commands.add_parser("push", help="Configure Apple push delivery on this node")
    push.add_argument("operation", choices=["enable", "disable", "status"])
    push.add_argument("--key", type=Path)
    push.add_argument("--key-id")
    push.add_argument("--team-id")
    push.add_argument("--topic", default="app.personalagent.workspace")
    push.add_argument("--environment", choices=["development", "production"])
    web = commands.add_parser("web", help="Manage explicit loopback web previews")
    web.add_argument("operation", choices=["add", "discover", "remove", "list"])
    web.add_argument("name", nargs="?")
    web.add_argument("port", nargs="?", type=int)
    revoke = commands.add_parser("revoke")
    revoke.add_argument("id")
    edit = commands.add_parser(
        "set-grants", help="Replace one active pairing's grants without changing its key"
    )
    edit.add_argument("id")
    edit.add_argument(
        "--grants", required=True, help="Entire new comma-separated list or 'none' for status only"
    )
    invite = commands.add_parser("invite")
    invite.add_argument("--grants", help="Comma-separated capabilities")
    invite.add_argument("--json", action="store_true", help="Private, one-use pairing data")
    args = parser.parse_args()
    home = args.home.expanduser().absolute()
    if args.action == "init":
        if args.capture and (
            sys.platform != "darwin"
            or not args.capture.is_file()
            or not os.access(args.capture, os.X_OK)
        ):
            parser.error("Use an executable macOS capture helper")
        if args.windows_screen:
            from .windows_screen import WORKER, supported

            if not supported():
                parser.error("Windows screen sharing requires Windows, pywin32 and Pillow")
            args.capture = WORKER
        projects = {path.resolve().name: path.resolve(strict=True) for path in args.project}
        if len(projects) != len(args.project) or not all(path.is_dir() for path in projects.values()):
            parser.error("Use distinct project directory names")
        settings = Settings(
            name=args.name,
            role=args.role,
            port=args.port,
            projects=projects,
            address="127.0.0.1" if args.loopback or args.via_host is not None else tailnet_ip(),
            via_host=args.via_host,
            gateway=args.gateway.resolve(strict=True) if args.gateway else None,
            terminal=args.terminal,
            capture=args.capture.resolve(strict=True) if args.capture else None,
            resume=args.resume,
            directory=home / "deliveries",
        )
        settings.initialize(home)
        certificate(home, settings)
        print(f"Created {home / 'config.json'}")
        return
    settings = Settings.load(home)
    store = Store(home)
    if args.action == "skydive":
        import asyncio

        from .skydive import disable, identify, probe

        if (args.operation == "enable") != bool(args.helper):
            parser.error("Only enable expects --helper")
        if args.operation == "status":
            print("disabled" if not settings.skydive else asyncio.run(probe(settings.skydive)))
            return
        if args.operation == "disable":
            settings.replace(home, skydive=None)
            count = disable(store)
            print(f"Removed desktop access from {count} pairings. Restart the node.")
            return
        if settings.role != "primary" or "screen" not in capabilities(settings):
            parser.error("Set up screen viewing on a primary Mac first")
        try:
            helper = identify(args.helper.expanduser().absolute())
            if helper.path.name != "WorkspaceSkydive":
                parser.error("Select the installed WorkspaceSkydive executable")
            settings.replace(home, skydive=helper)
        except (OSError, ValueError):
            parser.error("Check that the local helper is executable and not writable by other accounts")
        print("Restart the node. No pairing has been granted desktop access.")
        return
    if args.action == "models":
        if settings.gateway is None:
            parser.error("A Workspace gateway is required")
        if (args.operation == "list") != (args.model is None):
            parser.error("Use models list, models allow MODEL or models remove MODEL")
        models = set(settings.chat_models)
        if args.operation == "list":
            print(json.dumps(sorted(models)))
            return
        if args.operation == "allow":
            models.add(args.model)
        else:
            models.discard(args.model)
        settings.replace(home, chat_models=sorted(models))
        print("Restart this node. This does not switch the gateway default or change other agents.")
        return
    if args.action == "monitor":
        from .monitor import configure

        try:
            configure(home, settings, args.operation, args.label, args.source)
        except (ValueError, OSError):
            parser.error("Check the label, local source name and monitor configuration")
        return
    if args.action in ("cache", "coordinator"):
        from .cache_peers import CachePeer, Peers
        from .plan_worker import Coordinators

        peers = Peers(store, settings) if args.action == "cache" else Coordinators(store, settings)
        if (args.operation == "forget") != bool(args.device):
            parser.error("Only forget expects an additional device ID")
        try:
            if args.operation == "identity":
                if args.action == "coordinator" and (settings.role != "host" or not settings.gateway):
                    parser.error("Only the configured assistant host can coordinate jobs")
                print(CachePeer.describe(home, settings).model_dump_json())
            elif args.operation == "trust":
                if sys.stdin.isatty():
                    parser.error("Provide the verified destination identity on standard input")
                peer = CachePeer.model_validate_json(sys.stdin.buffer.read(8192))
                peers.trust(peer)
                print("Trusted destination", peer.id, peer.pin)
            elif args.operation == "list":
                for peer in peers.all().values():
                    print(peer.id, peer.pin)
            else:
                print("Removed" if peers.remove(args.device) else "Not registered")
        except (ValueError, OSError):
            parser.error(
                "Invalid destination. Check the role, address, certificate and existing trust record."
            )
        return
    if args.action == "bark":
        from .bark import configure, load_secret

        if args.operation == "status":
            print("enabled" if load_secret(home) else "disabled")
        else:
            configure(home, args.operation == "enable")
            print("Restart this Workspace node for the Bark setting to take effect.")
    elif args.action == "push":
        if args.operation == "status":
            print(settings.push.environment if settings.push else "disabled")
            return
        value = None
        if args.operation == "enable":
            from .push import Provider

            if not all([args.key, args.key_id, args.team_id, args.environment]):
                parser.error("Supply --key, --key-id, --team-id and --environment")
            try:
                value = PushSettings(
                    key=args.key.expanduser().absolute(),
                    key_id=args.key_id,
                    team_id=args.team_id,
                    topic=args.topic,
                    environment=args.environment,
                )
                Provider(value)
            except (ValueError, OSError, ImportError, TypeError):
                parser.error("Check the private signing key, team, topic and optional push dependencies")
        settings.replace(home, push=value)
        print("Restart this Workspace node for the push setting to take effect.")
    elif args.action == "web":
        previews = dict(settings.previews)
        projects = set(settings.web_projects)
        if args.operation == "list":
            print(json.dumps(dict(previews=previews, discover=sorted(projects)), ensure_ascii=False))
            return
        if not args.name or (args.operation == "add") != (args.port is not None):
            parser.error("Use web add NAME PORT, web discover PROJECT or web remove NAME")
        if args.operation == "add":
            previews[args.name] = f"http://127.0.0.1:{args.port}"
        elif args.operation == "discover":
            projects.add(args.name)
        else:
            projects.discard(args.name)
            previews.pop(args.name, None)
        try:
            settings.replace(home, previews=previews, web_projects=sorted(projects))
        except ValueError:
            parser.error("Check the web port, authorized project name and current configuration")
        print("Restart this Workspace node to apply the updated web list.")
    elif args.action == "clients":
        print(json.dumps(store.clients(), indent=2, ensure_ascii=False))
    elif args.action == "revoke":
        if not store.revoke(args.id):
            parser.error("No active client with that ID")
    elif args.action in ("invite", "set-grants"):
        available = capabilities(settings)
        # New transfer and viewing features must be selected explicitly.
        if args.grants is None:
            grants = available & {"chat", "sessions", "resume", "terminal"}
        elif args.grants == "none":
            grants = set()
        else:
            grants = {name.strip() for name in args.grants.split(",")}
        if not grants <= available:
            parser.error(f"Available grants: {sorted(available)}")
        if "skydive" in grants and "screen" not in grants:
            parser.error("Desktop assistance requires screen viewing")
        if "resume" in grants and "sessions" not in grants:
            parser.error("The resume grant also needs sessions")
        if "replies" in grants and "sessions" not in grants:
            parser.error("The replies grant also needs sessions")
        if "upload" in grants and "files" not in grants:
            parser.error("The upload grant also needs files")
        if args.action == "set-grants":
            if not store.set_grants(args.id, grants):
                parser.error("No active client with that ID")
            print("Updated pairing: " + (", ".join(sorted(grants)) or "status only"))
            return
        payload = store.invite(settings, grants)
        encoded = json.dumps(payload, separators=(",", ":"), ensure_ascii=False)
        if args.json:
            print(encoded)
        else:
            if not sys.stdout.isatty():
                parser.error("Use a private terminal to display this QR code")
            print("Single use · expires in 5 minutes · " + ", ".join(sorted(grants)))
            if "terminal" in grants:
                print("Terminal grants full shell access as this operating system user.")
            if "skydive" in grants:
                print("Skydive can control the Mac and interact with signed-in applications.")
            qr = qrcode.QRCode(border=2)
            qr.add_data(encoded)
            qr.print_ascii(invert=True)
    elif args.action == "serve":
        if settings.address != "127.0.0.1" and settings.address != tailnet_ip():
            parser.error("Connect to the configured Tailscale device first")
        certificate(home, settings)
        uvicorn.run(
            create_app(home, settings),
            host=settings.address,
            port=settings.port,
            ssl_keyfile=str(home / "identity.key"),
            ssl_certfile=str(home / "identity.pem"),
            proxy_headers=False,
            access_log=False,
            server_header=False,
            ws_max_size=262144,
        )


if __name__ == "__main__":
    main()
