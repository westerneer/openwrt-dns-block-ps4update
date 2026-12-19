#!/usr/bin/env python3
"""Stateful UCI mock with global and private (-P) savedirs."""
import copy
import json
import os
import shlex
import subprocess
import sys

STATE_DIR = os.environ["MOCK_STATE_DIR"]
COMMITTED_PATH = os.path.join(STATE_DIR, "committed.json")
GLOBAL_PATH = os.path.join(STATE_DIR, "global.json")
GLOBAL_BASE_PATH = os.path.join(STATE_DIR, "global-base.json")


def load(path):
    with open(path, "r", encoding="utf-8") as handle:
        return json.load(handle)


def save(path, value):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(value, handle)
    os.replace(tmp, path)


def empty_package():
    return {"order": [], "sections": {}}


def package(data, name):
    return data.setdefault(name, empty_package())


def resolve_name(data, pkg_name, ref):
    pkg = data[pkg_name]
    if ref.startswith("@"):
        if "[" not in ref or not ref.endswith("]"):
            raise KeyError(ref)
        wanted_type, raw_index = ref[1:].split("[", 1)
        index = int(raw_index[:-1])
        matches = [name for name in pkg["order"] if pkg["sections"][name]["type"] == wanted_type]
        return matches[index]
    if ref not in pkg["sections"]:
        raise KeyError(ref)
    return ref


def split_ref(data, ref):
    parts = ref.split(".")
    if len(parts) < 2:
        raise KeyError(ref)
    pkg_name = parts[0]
    name = resolve_name(data, pkg_name, parts[1])
    option = ".".join(parts[2:]) if len(parts) > 2 else None
    return pkg_name, name, option


def parse_args(argv):
    private_dir = None
    quiet = False
    args = list(argv)
    while args and args[0].startswith("-"):
        if args[0] == "-q":
            quiet = True
            args.pop(0)
        elif args[0] == "-P":
            args.pop(0)
            if not args:
                raise ValueError("missing -P path")
            private_dir = args.pop(0)
        else:
            raise ValueError("unsupported option")
    return private_dir, quiet, args


def apply_delta(current, base, desired, pkg_name):
    result = copy.deepcopy(current)
    current_pkg = package(result, pkg_name)
    base_pkg = base.get(pkg_name, empty_package())
    desired_pkg = desired.get(pkg_name, empty_package())
    all_names = set(base_pkg["sections"]) | set(desired_pkg["sections"])
    for name in all_names:
        if name not in desired_pkg["sections"]:
            current_pkg["sections"].pop(name, None)
            if name in current_pkg["order"]:
                current_pkg["order"].remove(name)
        elif name not in base_pkg["sections"]:
            current_pkg["sections"][name] = copy.deepcopy(desired_pkg["sections"][name])
            if name not in current_pkg["order"]:
                desired_index = desired_pkg["order"].index(name)
                current_pkg["order"].insert(min(desired_index, len(current_pkg["order"])), name)
        else:
            old_sec = base_pkg["sections"][name]
            new_sec = desired_pkg["sections"][name]
            target = current_pkg["sections"].setdefault(name, copy.deepcopy(new_sec))
            if old_sec["type"] != new_sec["type"]:
                target["type"] = new_sec["type"]
            old_opts, new_opts = old_sec["options"], new_sec["options"]
            for key in set(old_opts) | set(new_opts):
                if key not in new_opts:
                    target["options"].pop(key, None)
                elif key not in old_opts or old_opts[key] != new_opts[key]:
                    target["options"][key] = copy.deepcopy(new_opts[key])
    return result


def format_value(value):
    return str(value).replace("'", "'\\''")


def emit_changes(base, desired, pkg_name):
    base_pkg = base.get(pkg_name, empty_package())
    new_pkg = desired.get(pkg_name, empty_package())
    for name in sorted(set(base_pkg["sections"]) | set(new_pkg["sections"])):
        if name not in base_pkg["sections"]:
            sec = new_pkg["sections"][name]
            print(f"{pkg_name}.{name}='{format_value(sec['type'])}'")
            for key, value in sec["options"].items():
                if isinstance(value, list):
                    for item in value:
                        print(f"{pkg_name}.{name}.{key}+='{format_value(item)}'")
                else:
                    print(f"{pkg_name}.{name}.{key}='{format_value(value)}'")
        elif name not in new_pkg["sections"]:
            print(f"-{pkg_name}.{name}")
        else:
            old_sec = base_pkg["sections"][name]
            new_sec = new_pkg["sections"][name]
            if old_sec["type"] != new_sec["type"]:
                print(f"{pkg_name}.{name}='{format_value(new_sec['type'])}'")
            old_opts, new_opts = old_sec["options"], new_sec["options"]
            for key in sorted(set(old_opts) | set(new_opts)):
                if key not in new_opts:
                    print(f"-{pkg_name}.{name}.{key}")
                    continue
                if key not in old_opts:
                    value = new_opts[key]
                    if isinstance(value, list):
                        for item in value:
                            print(f"{pkg_name}.{name}.{key}+='{format_value(item)}'")
                    else:
                        print(f"{pkg_name}.{name}.{key}='{format_value(value)}'")
                    continue
                old_value, new_value = old_opts[key], new_opts[key]
                if old_value == new_value:
                    continue
                if isinstance(old_value, list) and isinstance(new_value, list):
                    for item in old_value:
                        if item not in new_value:
                            print(f"{pkg_name}.{name}.{key}-='{format_value(item)}'")
                    for item in new_value:
                        if item not in old_value:
                            print(f"{pkg_name}.{name}.{key}+='{format_value(item)}'")
                else:
                    print(f"{pkg_name}.{name}.{key}='{format_value(new_value)}'")


try:
    PRIVATE_DIR, _QUIET, ARGS = parse_args(sys.argv[1:])
except ValueError:
    sys.exit(1)

if PRIVATE_DIR and os.path.exists(os.path.join(STATE_DIR, "no_p_support")):
    sys.exit(1)
if not ARGS:
    sys.exit(1)
COMMAND, ARGS = ARGS[0], ARGS[1:]

fail_file = os.path.join(STATE_DIR, "fail_uci_once")
if os.path.exists(fail_file):
    wanted = open(fail_file, encoding="utf-8").read().strip()
    if wanted == COMMAND:
        os.unlink(fail_file)
        sys.exit(1)
batch_fail_file = os.path.join(STATE_DIR, "fail_batch_command_once")
if os.environ.get("MOCK_IN_BATCH") == "1" and os.path.exists(batch_fail_file):
    wanted = open(batch_fail_file, encoding="utf-8").read().strip()
    if wanted == COMMAND:
        os.unlink(batch_fail_file)
        sys.exit(1)

committed = load(COMMITTED_PATH)
if PRIVATE_DIR:
    view_path = os.path.join(PRIVATE_DIR, "mock-view.json")
    base_path = os.path.join(PRIVATE_DIR, "mock-base.json")
    if not os.path.exists(view_path):
        save(view_path, committed)
        save(base_path, committed)
    private_view = load(view_path)
    base = load(base_path)
    global_saved_view = load(GLOBAL_PATH)
    global_saved_base = load(GLOBAL_BASE_PATH)
    view = copy.deepcopy(committed)
    if global_saved_view != global_saved_base:
        for rebase_package in set(global_saved_base) | set(global_saved_view):
            view = apply_delta(view, global_saved_base, global_saved_view, rebase_package)
    for private_package in set(base) | set(private_view):
        view = apply_delta(view, base, private_view, private_package)
else:
    view_path = GLOBAL_PATH
    saved_view = load(view_path)
    saved_base = load(GLOBAL_BASE_PATH)
    if saved_view == saved_base:
        view = copy.deepcopy(committed)
    else:
        view = copy.deepcopy(committed)
        for rebase_package in set(saved_base) | set(saved_view):
            view = apply_delta(view, saved_base, saved_view, rebase_package)
    base = copy.deepcopy(committed)
    save(view_path, view)
    save(GLOBAL_BASE_PATH, base)

try:
    if COMMAND == "get":
        pkg_name, name, option = split_ref(view, ARGS[0])
        sec = view[pkg_name]["sections"][name]
        value = sec["type"] if option is None else sec["options"][option]
        print(" ".join(value) if isinstance(value, list) else value)
    elif COMMAND == "show":
        pkg_name, name, option = split_ref(view, ARGS[0])
        if option is not None:
            raise KeyError(ARGS[0])
        sec = view[pkg_name]["sections"][name]
        print(f"{pkg_name}.{name}={sec['type']}")
        for key, value in sec["options"].items():
            values = value if isinstance(value, list) else [value]
            for item in values:
                print(f"{pkg_name}.{name}.{key}='{item}'")
    elif COMMAND == "set":
        ref, value = ARGS[0].split("=", 1)
        parts = ref.split(".")
        pkg_name = parts[0]
        pkg = package(view, pkg_name)
        if len(parts) == 2:
            raw_name = parts[1]
            if raw_name.startswith("@"):
                name = resolve_name(view, pkg_name, raw_name)
                pkg["sections"][name] = {"type": value, "options": {}}
            else:
                name = raw_name
                if name not in pkg["sections"]:
                    pkg["order"].append(name)
                pkg["sections"][name] = {"type": value, "options": {}}
        else:
            pkg_name, name, option = split_ref(view, ref)
            view[pkg_name]["sections"][name]["options"][option] = value
        save(view_path, view)
    elif COMMAND == "add_list":
        ref, value = ARGS[0].split("=", 1)
        pkg_name, name, option = split_ref(view, ref)
        options = view[pkg_name]["sections"][name]["options"]
        current = options.get(option, [])
        if not isinstance(current, list):
            current = [current]
        if value not in current:
            current.append(value)
        options[option] = current
        save(view_path, view)
    elif COMMAND == "del_list":
        ref, value = ARGS[0].split("=", 1)
        pkg_name, name, option = split_ref(view, ref)
        options = view[pkg_name]["sections"][name]["options"]
        current = options[option]
        if not isinstance(current, list):
            current = [current]
        if value not in current:
            raise KeyError(value)
        remaining = [entry for entry in current if entry != value]
        if remaining:
            options[option] = remaining
        else:
            options.pop(option, None)
        save(view_path, view)
    elif COMMAND in ("delete", "del"):
        pkg_name, name, option = split_ref(view, ARGS[0])
        if option is None:
            del view[pkg_name]["sections"][name]
            view[pkg_name]["order"].remove(name)
        else:
            del view[pkg_name]["sections"][name]["options"][option]
        save(view_path, view)
    elif COMMAND == "changes":
        pkg_name = ARGS[0]
        if PRIVATE_DIR:
            inject_file = os.path.join(STATE_DIR, f"inject_private_unrelated_{pkg_name}")
            if os.path.exists(inject_file) and view.get(pkg_name) != base.get(pkg_name):
                os.unlink(inject_file)
                pkg = package(view, pkg_name)
                pkg["sections"]["intruder"] = {"type": "mock", "options": {"value": "pending"}}
                if "intruder" not in pkg["order"]:
                    pkg["order"].append("intruder")
                save(view_path, view)
            global_inject = os.path.join(STATE_DIR, f"inject_global_unrelated_{pkg_name}")
            if os.path.exists(global_inject) and view.get(pkg_name) != base.get(pkg_name):
                os.unlink(global_inject)
                global_view = load(GLOBAL_PATH)
                pkg = package(global_view, pkg_name)
                pkg["sections"]["concurrent"] = {"type": "mock", "options": {"value": "pending"}}
                if "concurrent" not in pkg["order"]:
                    pkg["order"].append("concurrent")
                save(GLOBAL_PATH, global_view)
        emit_changes(base, view, pkg_name)
        fixture = os.path.join(STATE_DIR, "changes_fixture")
        if PRIVATE_DIR and os.path.exists(fixture) and view.get(pkg_name) != base.get(pkg_name):
            print(open(fixture, encoding="utf-8").read(), end="")
    elif COMMAND == "batch":
        if PRIVATE_DIR:
            raise ValueError("batch with -P is unsupported in this mock")
        # Real `uci batch` reports individual failures but continues and exits 0.
        for raw_line in sys.stdin:
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue
            parts = shlex.split(line)
            child_env = os.environ.copy()
            child_env["MOCK_IN_BATCH"] = "1"
            subprocess.run([sys.executable, __file__] + parts, env=child_env, check=False)
    elif COMMAND == "commit":
        pkg_name = ARGS[0]
        if PRIVATE_DIR:
            # Real UCI sets CLI_FLAG_NOCOMMIT for -P: successful no-op.
            sys.exit(0)
        latest = load(COMMITTED_PATH)
        merged = apply_delta(latest, base, view, pkg_name)
        save(COMMITTED_PATH, merged)
        save(GLOBAL_PATH, merged)
        save(GLOBAL_BASE_PATH, merged)
    elif COMMAND == "revert":
        pkg_name = ARGS[0]
        if PRIVATE_DIR:
            current = load(COMMITTED_PATH)
            view[pkg_name] = copy.deepcopy(current.get(pkg_name, empty_package()))
            base[pkg_name] = copy.deepcopy(current.get(pkg_name, empty_package()))
            save(view_path, view)
            save(base_path, base)
        else:
            current = load(COMMITTED_PATH)
            view[pkg_name] = copy.deepcopy(current.get(pkg_name, empty_package()))
            base[pkg_name] = copy.deepcopy(current.get(pkg_name, empty_package()))
            save(view_path, view)
            save(GLOBAL_BASE_PATH, base)
    else:
        print(f"unsupported mock uci command: {COMMAND}", file=sys.stderr)
        sys.exit(2)
except (KeyError, IndexError, ValueError):
    sys.exit(1)
