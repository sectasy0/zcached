# Contributing

For a major change, open an issue first and describe what you want to change.
Small fixes can go straight to a pull request.

The [code style](#code-style) below is mandatory. A pull request that breaks one
of its rules is not merged until the code follows it, even if it works and all
tests pass.

## Before you open a pull request

Run these commands. All of them must succeed:

```sh
zig fmt --check .
zig build test
zig build e2e
```

Run the following as well when it applies:

| Change | Command |
| --- | --- |
| Threads, locks, atomics, or the runtime | `zig build test-race -Dsanitize-thread=true` |
| The Zig or C client | `zig build e2e-client` |
| Anything that depends on the operating system | `zig build test-windows -Dtarget=x86_64-windows` |
| Performance | The benchmark in [benchmarking.md](benchmarking.md), before and after |

A bug fix needs a test that fails without the fix.

## Commits

Write the subject as `type: what changes`, in the imperative and without a
period at the end. The types are `feat`, `fix`, `perf`, `refactor`, `test`,
`docs`, `style`, `chore`, and `ci`. Explain the reason in the body if the
subject does not make it obvious.

Do not mix formatting with a change of behavior. Put them in separate commits.

## Code style

Code is read far more often than it is written. A reader must be able to see the
steps of a function without decoding dense lines. Vertical space is free, so use
it.

`zig fmt` is necessary but not sufficient. It keeps a 200-column line and a
function without a single blank line exactly as they are.

### 1. Lines have at most 100 columns

This applies to code and comments. The only exception is a string literal that
would have to be cut in the middle of a line of output. Such a literal stands
alone on its line.

A literal with several lines of output is split after every `\n`:

```zig
// Wrong
"# Server\r\nzcached_version:{s}\r\nworkers:{d}\r\n",

// Right
"# Server\r\n" ++
    "zcached_version:{s}\r\n" ++
    "workers:{d}\r\n",
```

### 2. Arguments are on one line, or each on its own

There is nothing in between. End a split list with a trailing comma, and
`zig fmt` does the rest. The same applies to parameters, fields, and array
elements, except for tables of numbers.

```zig
// Wrong
self.submit(.Info, scratch.format(.Info, label,
    payload, length), false);

// Right
self.submit(
    .Info,
    scratch.format(.Info, label, payload, length),
    false,
);
```

A last argument that is a struct or array literal may open on the line of the
call:

```zig
return self.execute(.{
    .command = "RENAME",
    .arguments = &.{ .{ .str = source }, .{ .str = destination } },
});
```

### 3. Bodies have braces

The only body without braces is a guard: an `if` without `else` that leaves with
`return`, `break`, `continue`, `unreachable`, `@panic`, or `@compileError`, and
fits on one line.

```zig
// Right: a guard
if (self.consumed == 0) return;

// Wrong
if (due) self.commit_requested.signal();
for (&self.copied) |*counter| sum += counter.bytes.load(.acquire);

// Right
if (due) {
    self.commit_requested.signal();
}

for (&self.copied) |*counter| {
    sum += counter.bytes.load(.acquire);
}
```

If one branch of an `if` statement has braces, all of them have braces. A
multi-line `catch` has a block, too. A `defer` or `errdefer` may hold a short
`if` or `for` on the same line.

### 4. A blank line separates steps

Put a blank line:

- after a guard, unless another guard follows,
- before and after every statement that spans several lines,
- before a declaration that follows a call or an assignment,
- before `return`, `break`, and `continue`, unless the block has only one other
  statement,
- before a comment that describes the next step.

Keep these together:

- a resource and the `defer` or `errdefer` that releases it, with a blank line
  after them,
- a variable and the loop or condition right below that uses it.

```zig
// Wrong
fn pop(self: *Queue) ?Item {
    self.mutex.lock();
    defer self.mutex.unlock();
    const item = self.first orelse return null;
    self.first = item.next;
    if (self.first == null) self.last = null;
    return item;
}

// Right
fn pop(self: *Queue) ?Item {
    self.mutex.lock();
    defer self.mutex.unlock();

    const item = self.first orelse return null;
    self.first = item.next;

    if (self.first == null) {
        self.last = null;
    }

    return item;
}
```

### 5. Conditions and operators

Split a condition that does not fit after each `and` or `or`, one operand per
line:

```zig
if (self.main_fiber.parked and
    self.main_fiber.wait == .future and
    self.main_fiber.wait.future == fiber)
{
    enqueue(self, &self.main_fiber);
}
```

An `if` expression is on one line, or has its condition, both values, and `else`
on separate lines. Never put a multi-line `if` inside an argument, a field, or
an arithmetic expression. Give its value a name first:

```zig
// Wrong
const mask: u32 = (if (key.interest == .read)
    @as(u32, linux.POLL.IN)
else
    @as(u32, linux.POLL.OUT)) |
    linux.POLL.ERR | linux.POLL.HUP;

// Right
const wanted: u32 = if (key.interest == .read) linux.POLL.IN else linux.POLL.OUT;
const mask = wanted | linux.POLL.ERR | linux.POLL.HUP;
```

### 6. Functions do one thing

A new function has at most 70 lines and at most four levels of nesting. Handle
errors and special cases first and leave, so that the main path is not indented.
Move a step that needs a comment to be found into a function with a good name.

Tests, functions that return a type, and a `switch` that only dispatches may be
longer. Some older functions exceed the limit. Do not make them longer. Split
them when you change them substantially.

### 7. Declarations

- A file outside `src/tests` starts with a `//!` comment that says what it is for, followed by a
  blank line and the imports.
- A blank line separates functions, types, and tests.
- A field or declaration with a comment has a blank line above it, unless it is
  the first.
- Types are `PascalCase`, functions are `camelCase`, and variables and fields
  are `snake_case`. Names that belong to the C API or to an operating system
  keep their original form. A few older helpers still have `snake_case` function
  names; do not add more.
- A name says what a value means. Use `remaining_bytes`, not `n` or `tmp`.
  Loop indexes may be short.

### 8. Comments

- Write complete sentences in English.
- Explain why: a constraint, an invariant, an order that matters. Do not repeat
  what the code says.
- A function says what its caller cannot see from the signature, such as who owns
  the result, which lock must be held, and what an error leaves behind.
- Put a comment above the code, not at the end of the line, unless it is a short
  note on one field or `switch` prong.
- Do not commit code that is commented out.

## Review checklist

- [ ] No line of code or comment is longer than 100 columns.
- [ ] Every argument list is on one line or has one argument per line.
- [ ] Only one-line guards have no braces.
- [ ] Steps are separated by blank lines, and a resource stands with its `defer`.
- [ ] No multi-line `if` is hidden inside another expression.
- [ ] New functions have at most 70 lines and four levels of nesting.
- [ ] Comments explain why.
- [ ] Formatting and behavior are in separate commits.
