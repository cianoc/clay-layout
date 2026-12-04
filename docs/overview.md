# clay-layout API

A Common Lisp port of [Clay](https://github.com/nicbarker/clay), the immediate-mode UI layout library. This is the reference for the exported symbols, generated from their docstrings by [Staple](https://shinmera.github.io/staple/).

This page covers the layout engine, package `clay-layout`. The other systems have their own pages:

- [clay-layout/sdl2](clay-layout/sdl2/index.html), package `clay-sdl2`: draws render commands with SDL2.
- [clay-layout/widgets](clay-layout/widgets/index.html), package `clay-widgets`: a single-line text field, independent of the platform.
- [clay-layout/widgets-sdl2](clay-layout/widgets-sdl2/index.html), package `clay-widgets-sdl2`: SDL2 keyboard, text input and clipboard for the widgets.

To learn the library, start with the tutorials:

- [A task list window](../../tutorials/tutorial.md): opening a window, layout, text and clicks with SDL2.
- [A dropdown widget](../../tutorials/tutorial-dropdown.md): a reusable widget with custom drawing and a floating list.
- [An animated accordion](../../tutorials/tutorial-transitions.md): height, color, enter and exit transitions.
- [A line graph](../../tutorials/tutorial-graph.md): a custom element drawn with SDL calls, with a minimum size.
- [A table](../../tutorials/tutorial-table.md): columns that line up while their text wraps, and a scrolling body under a fixed header.
- [Drawing only when something changes](../../tutorials/tutorial-on-demand.md): an event-driven loop that sleeps while idle.

The [topic-grouped reference](../reference.md) covers the same symbols, arranged by task.
