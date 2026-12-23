# Heading Level One

## Heading Level Two

### Heading Level Three

#### Heading Level Four

##### Heading Level Five

###### Heading Level Six

Paragraph text with **strong emphasis**, *italic emphasis*, ~~strikethrough~~, `inlineCode()`, an [external link](https://bharath.vbcr.dev), a [[Contrast Matrix]] wikilink, and a footnote reference[^1].

> Blockquote surface copy verifying WCAG 2.2 AA foreground and border contrast across themes.

- First unordered list item
- Second unordered list item

1. First ordered list item
2. Second ordered list item

- [x] Completed task item
- [ ] Pending task item

---

| Element | Surface | Threshold |
| --- | --- | --- |
| Heading | Markdown | 4.5:1 |
| Border | Non-text | 3.0:1 |

```js
const threshold = 4.5;
export const passes = (ratio) => ratio >= threshold;
```

```mermaid
flowchart LR
    A[Markdown AST] --> B[Contrast Gate]
```

[^1]: Footnote definition verifying contrast and backref styling.
