# Math and Diagrams

MarkDev renders LaTeX mathematics with Core Text and Mermaid diagrams natively — with no WebView and no network requests.

Return to [[Welcome]] or continue to [[Linking Notes]].

## Inline and display math

Inline expressions such as $E = mc^2$ and $\sum_{i=1}^{n} i = \frac{n(n+1)}{2}$ flow directly with surrounding prose.

Display equations render centered on their own block:

$$\int_{0}^{\infty} e^{-x^2}\,dx = \frac{\sqrt{\pi}}{2}$$

$$f(\omega) = \int_{-\infty}^{\infty} f(t)\,e^{-2\pi i \omega t}\,dt$$

## Diagrams

Mermaid code fences render directly in Live Preview and Reading modes:

```mermaid
flowchart LR
    Notes[Markdown Notes] --> Parser[Rust Core Parser]
    Parser --> Preview[Native Live Preview]
    Parser --> Graph[Vault Link Graph]
    Graph --> Backlinks[Backlinks & Graph View]
```

Sequence diagrams work the same way:

```mermaid
sequenceDiagram
    participant Writer
    participant Editor
    participant Vault
    Writer->>Editor: Type [[Welcome]]
    Editor->>Vault: Resolve wikilink
    Vault-->>Editor: Open note & update backlinks
```

See also: [[Welcome]], [[Linking Notes]], and [[Shortcuts]].

#math #diagrams
