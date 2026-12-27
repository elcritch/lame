## Input events supplied by a host compositor or display backend.

when defined(nimony):
  {.feature: "lenientnils".}

import ./wire
include ./private/errorpragmas

type
  InputKind* = enum
    seatCapabilities
    pointerEnter
    pointerLeave
    pointerMotion
    pointerButton
    pointerAxis
    keyboardKeymap
    keyboardEnter
    keyboardLeave
    keyboardKey
    keyboardModifiers
    pointerRelativeMotion
    pointerGesture

  GestureKind* = enum
    gestureSwipe
    gesturePinch
    gestureHold

  GesturePhase* = enum
    gestureBegin
    gestureUpdate
    gestureEnd

  GestureEvent* = object
    kind*: GestureKind
    phase*: GesturePhase
    time*, fingers*: uint32
    dx*, dy*: WireFixed
    scale*: WireFixed ## Pinch scale relative to the beginning of the gesture.
    rotation*: WireFixed ## Clockwise degrees since the preceding pinch event.
    cancelled*: bool

  InputEvent* = object
    case kind*: InputKind
    of seatCapabilities:
      capabilities*: uint32
    of pointerEnter, pointerMotion:
      x*, y*: WireFixed
      motionTime*: uint32
    of pointerButton, keyboardKey:
      time*, code*, state*: uint32
      keysym*, baseKeysym*: uint32
        ## Optional XKB keysyms of a key, with the active modifiers and at the
        ## base level, for window manager key bindings. Zero when unknown.
    of pointerAxis:
      axisTime*, axis*: uint32
      value*: WireFixed
    of pointerRelativeMotion:
      motionUsec*: uint64
      dx*, dy*, dxUnaccel*, dyUnaccel*: WireFixed
    of pointerGesture:
      gesture*: GestureEvent
    of keyboardKeymap:
      format*, size*: uint32
      fd*: cint ## Borrowed for the duration of delivery.
    of keyboardEnter:
      keys*: seq[byte] ## Native-endian array of evdev keycodes.
    of keyboardModifiers:
      depressed*, latched*, locked*, group*: uint32
    of pointerLeave, keyboardLeave:
      discard

  InputHandler* = proc(event: InputEvent, width, height: int) {.closure, lameRaises.}

const
  SeatPointer* = 1'u32
  SeatKeyboard* = 2'u32
