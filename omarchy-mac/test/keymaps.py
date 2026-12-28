#!/usr/bin/env python3
"""Check the apple-* console keymaps against their XKB layouts, or write them.
A disk password is typed through XKB in setup and at Plymouth, and through the
keymap at a text prompt, so both must type the same."""

import ctypes
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

SHARE = Path(__file__).resolve().parent.parent / "share"
MAPS = SHARE / "kbd/keymaps"
KEYS = [*range(2, 14), *range(16, 28), *range(30, 42), 43, *range(44, 54), 57, 86]
LEVELS = ("plain", "shift", "altgr", "shift altgr")
SHIFT, OPTION, CAPS_LOCK, NUM_LOCK, KEYPAD_DOT = 42, 100, 58, 69, 83
KEYPAD = {0xf30f: ("KP_Comma", ","), 0xf310: ("KP_Period", ".")}
ALTGR_KEY, NO_SYMBOL = 0xf701, 0xf200
LATIN, DEAD_KEY, LETTER = 0, 4, 11
# The kernel's dead keys, in the order of linux/keyboard.h, by XKB name, and
# loadkeys' names where its dead_<name> is another key.
DEAD = ("grave acute circumflex tilde diaeresis cedilla macron breve abovedot abovering doubleacute caron ogonek "
        "iota voiced_sound semivoiced_sound belowdot hook horn stroke").split()
KERNEL_DEAD = {"breve", "doubleacute", "caron", "ogonek"}
# Maps with a euro whose own PC map declares iso-8859-1, after which loadkeys turns
# the euro into a currency sign, start from a near one that does not.
BASES = {"apple-pt-latin1": "us", "apple-is-latin1": "dk-latin1"}

xkb = ctypes.CDLL("libxkbcommon.so.0")
NO_DEFAULT_INCLUDES, NO_ENVIRONMENT_NAMES = 1, 2


class Names(ctypes.Structure):
  _fields_ = [(name, ctypes.c_char_p) for name in ("rules", "model", "layout", "variant", "options")]


pointer, number = ctypes.c_void_p, ctypes.c_uint32
for function, result, arguments in (
  ("xkb_context_new", pointer, [ctypes.c_int]),
  ("xkb_context_include_path_append", ctypes.c_int, [pointer, ctypes.c_char_p]),
  ("xkb_keymap_new_from_names", pointer, [pointer, ctypes.POINTER(Names), ctypes.c_int]),
  ("xkb_state_new", pointer, [pointer]),
  ("xkb_state_update_key", ctypes.c_int, [pointer, number, ctypes.c_int]),
  ("xkb_state_key_get_one_sym", number, [pointer, number]),
  ("xkb_keysym_get_name", ctypes.c_int, [number, ctypes.c_char_p, ctypes.c_size_t]),
  ("xkb_keysym_to_utf32", number, [number]),
):
  getattr(xkb, function).restype, getattr(xkb, function).argtypes = result, arguments


def in_map(character):
  # The rest of what XKB types is left out: loadkeys refuses U+201C and its like
  # without --unicode, and omarchy-mac-boot checks the boot image without it.
  return character == "€" or "\0" < character < "\u0100"


def keysym_name(symbol):
  buffer = ctypes.create_string_buffer(64)
  xkb.xkb_keysym_get_name(symbol, buffer, 64)
  return buffer.value.decode()


def xkb_types(layout, variant):
  context = xkb.xkb_context_new(NO_DEFAULT_INCLUDES | NO_ENVIRONMENT_NAMES)
  xkb.xkb_context_include_path_append(context, b"/usr/share/X11/xkb")
  names = Names(None, None, layout.encode(), variant.encode(), None)
  keymap = xkb.xkb_keymap_new_from_names(context, names, 0)
  if not keymap:
    sys.exit(f"XKB has no {layout}({variant})")

  def types(key, level, lock=None):
    # Press the keys themselves: a layout can leave Right Option without symbols.
    state = xkb.xkb_state_new(keymap)
    if lock:
      xkb.xkb_state_update_key(state, lock + 8, 1)
      xkb.xkb_state_update_key(state, lock + 8, 0)
    for held, modifier in ((level & 1, SHIFT), (level >> 1, OPTION)):
      if held:
        xkb.xkb_state_update_key(state, modifier + 8, 1)
    symbol = xkb.xkb_state_key_get_one_sym(state, key + 8)
    name = keysym_name(symbol)
    if name.startswith("dead_"):
      return name if name[5:] in DEAD else None
    typed = chr(xkb.xkb_keysym_to_utf32(symbol))
    return typed if in_map(typed) else None

  return types


def console_types(path):
  source = subprocess.run(["loadkeys", "-u", "-m", str(path)], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=True).stdout
  tables = {name.replace("_", " "): [int(value, 16) for value in re.findall("0x[0-9a-f]+", body)]
            for name, body in re.findall(r"unsigned short (\w+)_map\[NR_KEYS\] = \{(.*?)\};", source, re.S)}

  def types(key, level, lock=None):
    value = tables[LEVELS[level]][key] if LEVELS[level] in tables else NO_SYMBOL
    if value < 0xf000:
      return chr(value)
    kind, code = value >> 8 & 0xf, value & 0xff
    if kind == LETTER and lock == CAPS_LOCK:
      return types(key, level ^ 1)
    if kind in (LATIN, LETTER):
      return chr(code)
    if kind == DEAD_KEY and code < len(DEAD):
      return "dead_" + DEAD[code]
    if value in KEYPAD:
      return KEYPAD[value][1]
    return None if value == NO_SYMBOL else hex(value)

  return types


def differences(desktop, console):
  for key in KEYS:
    for level in range(4):
      wanted, capital = desktop(key, level), desktop(key, level, CAPS_LOCK)
      if wanted is None:
        continue
      # The kernel's Caps Lock swaps in the other Shift level, for letters only.
      letter = capital not in (None, wanted) and capital == desktop(key, level ^ 1)
      if console(key, level) != wanted or letter and console(key, level, CAPS_LOCK) != capital:
        yield key, level, wanted, letter
  dot = desktop(KEYPAD_DOT, 0, NUM_LOCK)
  if console(KEYPAD_DOT, 0) != dot:
    yield KEYPAD_DOT, 0, dot, False


def dead_keys(types):
  return {typed for key in KEYS for level in range(4) if (typed := types(key, level)) and typed.startswith("dead_")}


def loadkeys_name(key, typed, letter):
  if key == KEYPAD_DOT:
    return next(name for name, character in KEYPAD.values() if character == typed)
  if typed.startswith("dead_"):
    return "dead_k" + typed[5:] if typed[5:] in KERNEL_DEAD else typed
  if typed == "€":
    return "euro"
  if typed.isdigit() and typed.isascii():
    return "zero one two three four five six seven eight nine".split()[int(typed)]
  return ("+" if letter else "") + keysym_name(ord(typed))


def write(path, base, layout, variant):
  desktop, console = xkb_types(layout, variant), console_types(next(path.parent.glob(f"{base}.map*")))
  lines = [f"# What XKB {layout}({variant}) types, for the text console. Written by test/keymaps.py write.", f'include "{base}.map"',
           # A base can declare its tables, which shuts out Shift+AltGr's.
           "keymaps 3"]
  changes = [f"{LEVELS[level]} keycode {key} = {loadkeys_name(key, wanted, letter)}"
             for key, level, wanted, letter in differences(desktop, console)]
  path.write_text("\n".join(lines + changes) + "\n")


def main():
  if sys.argv[1:] not in (["check"], ["write"]):
    sys.exit("Usage: keymaps.py check|write")
  rows = [row.split() for row in (SHARE / "omarchy-platform/keymaps").read_text().splitlines() if row and not row.startswith("#")]
  wrong = []
  # The maps include kbd's from their own directory, so work where both are.
  with tempfile.TemporaryDirectory() as directory:
    tree = Path(directory, "keymaps")
    shutil.copytree("/usr/share/kbd/keymaps", tree, symlinks=True, ignore=shutil.ignore_patterns("apple-*"))
    shutil.copytree(MAPS, tree, dirs_exist_ok=True)
    for pc, mac, layout, variant in rows:
      pc_path = next(tree.glob(f"i386/*/{pc}.map.gz"))
      path = pc_path.parent / f"{mac}.map"
      if sys.argv[1] == "write":
        write(path, BASES.get(mac, pc), layout, variant)
        shutil.copyfile(path, MAPS / path.relative_to(tree))
      desktop, console = xkb_types(layout, variant), console_types(path)
      if console(OPTION, 0) != hex(ALTGR_KEY):
        wrong.append(f"{mac}: Right Option is not AltGr")
      # Some of XKB's Mac variants, such as se(mac), cannot type é.
      if lost := dead_keys(console_types(pc_path)) - dead_keys(desktop):
        wrong.append(f"{mac}: {layout}({variant}) lacks {', '.join(sorted(lost))}, which {pc} has")
      wrong += [f"{mac} {LEVELS[level]} keycode {key}: XKB types {wanted}, console {console(key, level) or 'nothing'}"
                for key, level, wanted, letter in differences(desktop, console)]
  if wrong:
    sys.exit("\n".join(wrong))


if __name__ == "__main__":
  main()
