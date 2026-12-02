"""Exercise native GTK 3 and Qt 6 xdg-shell popup behavior."""

import re

from session import ALT, CLIENT_ERROR, DOWN, ENTER, ESC, M, RIGHT, TAB, ensure_running, read_trace, require, wait_for


class App:
  def __init__(self, session, path, title):
    self.log = session.logs / f"{path.name}.log"
    self.process = session.start([path], name=path.name)
    self.name = path.name
    self.title = title
    self.toplevel = self.shell = self.surface = None
    wait_for(self.mapped, f"{self.name} toplevel attaching a buffer")

  def read(self, offset=0):
    ensure_running(self.process, self.log)
    return read_trace(self.log, offset)

  def offset(self):
    return self.log.stat().st_size

  def mapped(self):
    trace = self.read()
    title = re.search(rf'xdg_toplevel[#@](\d+)\.set_title\("{self.title}"\)', trace)
    if title:
      role = re.search(rf"xdg_surface[#@](\d+)\.get_toplevel\(new id xdg_toplevel[#@]{title[1]}\)", trace)
      if role:
        shell = re.search(rf"get_xdg_surface\(new id xdg_surface[#@]{role[1]}, wl_surface[#@](\d+)\)", trace)
        if shell and re.search(rf"wl_surface[#@]{shell[1]}\.attach\(wl_buffer", trace):
          self.toplevel, self.shell, self.surface = title[1], role[1], shell[1]
          return True
    return False

  def wait(self, pattern, offset, description, timeout=4):
    return wait_for(lambda: re.search(pattern, self.read(offset)), f"{self.name} {description}", timeout)

  def focused(self, surface=None):
    trace = self.read()
    events = re.findall(r"(?<!-> )wl_keyboard[#@]\d+\.(enter|leave)\(\d+, wl_surface[#@](\d+)", trace)
    return bool(events and events[-1] == ("enter", surface or self.surface))

  def pointed(self, surface=None):
    trace = self.read()
    events = re.findall(r"(?<!-> )wl_pointer[#@]\d+\.(enter|leave)\(\d+, wl_surface[#@](\d+)", trace)
    return bool(events and events[-1] == ("enter", surface or self.surface))

  def open_popup(self, controls):
    offset = self.offset()
    controls.button(RIGHT, 1)
    grab = self.wait(
      r"xdg_popup[#@](\d+)\.grab\(wl_seat[#@]\d+, (\d+)\)",
      offset, "requesting a popup grab",
    )
    self.wait(rf"wl_pointer[#@]\d+\.button\({grab[2]}, \d+, 273, 1\)",
         offset, "receiving the actual popup-grab button serial")
    shell = self.wait(rf"xdg_surface[#@](\d+)\.get_popup\(new id xdg_popup[#@]{grab[1]}, ",
             offset, "creating the anchored popup")
    surface = self.wait(rf"get_xdg_surface\(new id xdg_surface[#@]{shell[1]}, wl_surface[#@](\d+)\)",
              offset, "creating the popup wl_surface")
    self.wait(rf"xdg_popup[#@]{grab[1]}\.configure\(", offset, "receiving the popup configure")
    self.wait(rf"wl_surface[#@]{surface[1]}\.attach\(wl_buffer", offset, "attaching the popup buffer")
    wait_for(lambda: self.focused(surface[1]), f"{self.name} popup getting keyboard focus")
    controls.button(RIGHT, 0)
    return grab[1], surface[1]

  def closed(self, popup, offset, decision):
    self.wait(rf"xdg_popup[#@]{popup}\.destroy\(\)", offset, f"destroying popup on {decision}")
    # GTK's Wayland backend closes an externally dismissed popup itself.
    if self.name == "qt-popup" or decision != "outside click":
      self.wait(r"APP menu-closed", offset, f"reporting menu close on {decision}")

  def activate(self, controls, x, y):
    controls.point(x, y)
    wait_for(self.pointed, f"the pointer entering {self.name} toplevel")
    controls.click()
    wait_for(self.focused, f"{self.name} toplevel receiving keyboard focus")


def exercise(primary, other, controls, records):
  primary.activate(controls, 24, 75)
  mark = primary.offset()
  popup, surface = primary.open_popup(controls)
  controls.tap(DOWN)
  controls.tap(ENTER)
  primary.wait(r"APP menu-action Choice", mark, "activating Choice with the keyboard")
  primary.closed(popup, mark, "keyboard selection")
  wait_for(primary.focused, f"{primary.name} focus returning after keyboard selection")
  records.append({"check": "keyboard selection", "popup": popup, "wl_surface": surface})

  mark = primary.offset()
  popup, surface = primary.open_popup(controls)
  controls.tap(ESC)
  primary.closed(popup, mark, "Escape")
  require("APP menu-action" not in primary.read(mark), "Escape activated a menu item")
  wait_for(primary.focused, f"{primary.name} focus returning after Escape")
  records.append({"check": "Escape dismissal", "popup": popup, "wl_surface": surface})

  mark = primary.offset()
  popup, surface = primary.open_popup(controls)
  controls.point(280, 100)
  other_mark = other.offset()
  controls.click()
  primary.wait(rf"xdg_popup[#@]{popup}\.popup_done\(\)", mark, "receiving popup_done after an outside click")
  primary.closed(popup, mark, "outside click")
  wait_for(primary.focused, f"{primary.name} retaining focus after the dismissal click")
  other_trace = other.read(other_mark)
  require(not re.search(r"wl_pointer[#@]\d+\.button\(", other_trace),
      "The dismissal click reached the other toolkit window")
  require(not other.focused(), "The dismissal click transferred keyboard focus")
  other.activate(controls, 280, 100)
  require(not primary.focused(), "The original window kept keyboard focus after the next click")
  records.append({"check": "outside click consumed and next click transfers focus", "popup": popup, "wl_surface": surface})

  controls.chord(TAB, (ALT, 8))
  wait_for(primary.focused, f"{primary.name} focus via Alt+Tab")
  controls.chord(TAB, (ALT, 8))
  wait_for(other.focused, f"{other.name} focus via Alt+Tab")
  records.append({"check": "Alt+Tab cycles focus between the toolkit windows"})
  primary.activate(controls, 24, 75)

  mark = primary.offset()
  popup, surface = primary.open_popup(controls)
  controls.tap(DOWN)
  controls.tap(ENTER)
  primary.wait(r"APP menu-action Choice", mark, "activating Choice after the outside dismissal")
  primary.closed(popup, mark, "selection after the outside dismissal")
  wait_for(primary.focused, f"{primary.name} focus returning after the second selection")
  records.append({"check": "reopens and selects after compositor dismissal", "popup": popup, "wl_surface": surface})

  mark = primary.offset()
  controls.tap(M)
  primary.wait(rf"xdg_toplevel[#@]{primary.toplevel}\.set_maximized\(\)", mark, "requesting maximization")
  primary.wait(rf"xdg_toplevel[#@]{primary.toplevel}\.configure\(640, 480, array\[", mark, "receiving the output-sized maximize configure")
  primary.wait(rf"xdg_surface[#@]{primary.shell}\.set_window_geometry\(0, 0, 640, 480\)", mark, "applying the maximized geometry")
  primary.wait(r"APP maximized 1", mark, "reporting a maximized toolkit window state")
  mark = primary.offset()
  controls.tap(M)
  primary.wait(rf"xdg_toplevel[#@]{primary.toplevel}\.unset_maximized\(\)", mark, "requesting restore")
  primary.wait(rf"xdg_surface[#@]{primary.shell}\.set_window_geometry\(0, 0, 260, 190\)", mark, "restoring the original window geometry")
  primary.wait(r"APP maximized 0", mark, "reporting the restored toolkit window state")
  records.append({"check": "maximize and restore", "maximized_geometry": [640, 480], "restored_geometry": [260, 190]})


def check(session, binaries, first, records):
  titles = {"gtk": "LAME GTK3 popup smoke", "qt": "LAME Qt6 popup smoke"}
  second = "qt" if first == "gtk" else "gtk"
  primary = App(session, binaries / f"{first}-popup", titles[first])
  other = App(session, binaries / f"{second}-popup", titles[second])
  exercise(primary, other, session.input, records)
  for app in (primary, other):
    require(not re.search(CLIENT_ERROR, app.read()), f"{app.name} recorded a Wayland protocol error")
  records.append({"check": "both toolkits completed without Wayland protocol errors"})
