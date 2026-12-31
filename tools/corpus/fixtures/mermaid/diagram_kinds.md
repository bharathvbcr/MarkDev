# Mermaid Diagram Kinds Coverage Fixture

Minimal vendored fixture exercising the `state`, `er`, and `gantt` Mermaid diagram
kinds so corpus scans cover all six HTML-supported diagram types alongside
`flowchart`, `sequence`, and `class`.

```mermaid
stateDiagram-v2
  [*] --> Idle
  Idle --> Parsing : edit
  Parsing --> Rendered : complete
  Rendered --> [*]
```

```mermaid
erDiagram
  DOCUMENT ||--o{ SECTION : contains
  DOCUMENT {
    string id PK
    string title
  }
  SECTION {
    int line_start
  }
```

```mermaid
gantt
  title Release Verification
  dateFormat YYYY-MM-DD
  section Core
  Parser :done, p1, 2026-01-01, 5d
  Export :active, p2, after p1, 4d
```
