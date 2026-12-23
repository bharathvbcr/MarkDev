# ScholarLM AI Systems Architecture

> **Last Updated:** January 31, 2026
> **Version:** 1.0 (Production)
> **Scope:** WisDev Agent, Hybrid/Agentic RAG, Synthesis, Evaluation
>
> **Note:** This document provides a concise overview of AI systems. For comprehensive details including diagrams, technical specifications, and complete architecture flows, see [UNIFIED_INTELLIGENCE_ARCHITECTURE.md](./UNIFIED_INTELLIGENCE_ARCHITECTURE.md).

This document details the intelligent subsystems powering ScholarLM's research capabilities.

---

## 1. WisDev Agent (Research Planner)

**Role:** The WisDev Agent ("Wisdom Developer") acts as a research librarian, guiding users from a vague intent to a precise, multi-faceted search strategy.

**Service:** `services/wisdevAgentService.ts`

### 1.1 Interaction Model (The 6-Step Flow)

The agent engages the user in a structured conversation to build a "Topic Tree" before searching.

1. **Grammar & Domain**: Corrects query and detects domain (e.g., Medicine, CS).
2. **Adaptive Questions**: Asks 6 dynamic questions to refine scope.
3. **Topic Tree**: Generates a hierarchical map of the research topic.
4. **Query Generation**: Converts the plan into 5-15 parallel search queries.

### 1.2 The 6 Adaptive Questions

| ID | Question | Options Source | Adaptive Logic |
|----|----------|----------------|----------------|
| `q1_domain` | Research Domain? | Static | Filters subsequent options by domain. |
| `q2_scope` | Breadth? | Static | Determines query count (Focused=3, Exhaustive=15). |
| `q3_timeframe` | Time Period? | Static | Sets year filters. |
| `q4_subtopics` | Sub-topics? | **Dynamic (AI)** | Generated based on Query + Domain. |
| `q5_study_types` | Study Types? | **Dynamic (AI)** | Domain-specific (e.g., RCTs for Med, Benchmarks for CS). |
| `q6_exclusions` | Exclusions? | Free Text | Adds negative keywords/filters. |

### 1.3 Architecture Flow

```mermaid
sequenceDiagram
    participant User
    participant WisDev
    participant AI
    participant TopicTree
    
    User->>WisDev: "AI in cancer"
    WisDev->>AI: Detect Domain
    AI-->>WisDev: "Medicine"
    
    loop 6 Questions
        WisDev->>AI: Generate Options (Query + Domain)
        AI-->>WisDev: ["Diagnosis", "Treatment", "Prognosis"]
        WisDev->>User: Ask Question
        User->>WisDev: Select Answers
    end
    
    WisDev->>TopicTree: Generate Tree(Answers)
    TopicTree-->>User: Show Editable Tree
    User->>WisDev: Confirm Plan
    WisDev->>WisDev: Generate 15 Search Queries
```

---

## 2. RAG Architectures

ScholarLM employs two distinct RAG patterns depending on the user's need.

### 2.1 Hybrid RAG (Performance & Coverage)

**Service:** `services/hybridRAGService.ts`
**Goal:** Maximum recall and speed (~3s latency).

**Pipeline:**

1. **CAG Check**: Check Cache-Augmented Generation (CAG) for instant hit.
2. **Parallel Retrieval**: Fetch from 15+ APIs (Semantic Scholar, OpenAlex, etc.) + Vector DB (Pinecone).
3. **Fusion**: Combine results using Reciprocal Rank Fusion (RRF).
4. **Reranking**: Cross-Encoder (Gemini) reranks top 50 results.
5. **Cache**: Store result in CAG for future.

```mermaid
flowchart LR
    Query --> CAG{Cache Hit?}
    CAG -- Yes --> Return
    CAG -- No --> Parallel
    
    subgraph Parallel [Parallel Retrieval]
        S2[Semantic Scholar]
        OA[OpenAlex]
        Vec[Vector DB]
    end
    
    Parallel --> RRF[RRF Fusion]
    RRF --> Rerank[Cross-Encoder]
    Rerank --> Return
    Rerank -.-> CAG_Store[Update Cache]
```

### 2.2 Agentic & Recursive RAG (Deep Reasoning)

**Service:** `services/agenticRAGService.ts`
**Goal:** High precision for complex questions via an iterative/recursive loop.

**Capabilities:**

- **Self-Critique**: Evaluates if results actually answer the query.
- **Query Rewriting**: Fixes bad queries automatically.
- **Multi-Step**: Breaks down complex logic.

```mermaid
flowchart TD
    Start[Original Query] --> Plan[Create Query Plan]
    Plan --> Search[Search APIs/Vectors]
    Search --> Critique{Self-Critique}
    Critique -- "Low Relevance/Coverage" --> Rewrite[Rewrite Query]
    Rewrite --> Search
    Critique -- "Good Results" --> Synth[Synthesize Answer]
    Critique -- "Max Iterations" --> Synth
    Synth --> End[Final Answer]
```

**Logic Loop:**

```typescript
while (iterations < MAX && status != 'complete') {
  results = search(currentQuery);
  critique = evaluate(originalQuery, results);
  
  if (critique.isGood) {
    status = 'complete';
  } else {
    currentQuery = rewriteQuery(critique.issues);
    iterations++;
  }
}
```

---

## 3. Document Synthesis Engine

**Service:** `services/synthesisService.ts`

The synthesis engine transforms raw papers into structured knowledge artifacts.

```mermaid
flowchart LR
    Papers[Raw Paper Data] --> Context[Context Builder]
    Context --> Persona{Select Persona}
    Persona -- "Review" --> Synth[Thematic Synthesis]
    Persona -- "Table" --> Comp[Aspect Extraction]
    Synth --> JSON[Structured JSON]
    Comp --> JSON
    JSON --> MD[Markdown with Citations]
```

| **Contradictions**| Abstracts | Pairs of conflicting claims | Gemini 2.5 Flash |

### 3.2 Summarization Logic

The engine supports three levels of granularity for single or multi-paper summaries:

| Level | Instruction | Target Length |
|-------|-------------|---------------|
| **TLDR** | "Capture the main collective finding in one sentence." | < 30 words |
| **Brief** | "Short paragraph summarizing key findings." | 50-100 words |
| **Detailed** | "Comprehensive summary covering methods, results, and implications." | 200-300 words |

**Input Structure:** Raw metadata + Abstracts (concatenated with indices [1], [2]).
**Output Structure:** `{ summary: string, confidence: number }` (JSON).

### 3.3 Literature Review Prompt Strategy

...
(rest of section 3 remains same)
...
---

## 4. Hallucination & Evaluation Layer

**Service:** `services/evaluationService.ts`

To ensure scientific rigor, all AI outputs pass through a verification layer.

```mermaid
flowchart TD
    Response[AI Response] --> Extract[Extract factual claims]
    Extract --> Verify{Verify against Sources}
    Verify -- "Supported" --> Pass[High Confidence]
    Verify -- "Unsupported" --> Flag[Hallucination Alert]
    Verify -- "Partial" --> Warn[Hedging Required]
    Flag & Warn --> Score[Calculate Hallucination Score]
```

### 4.1 Hallucination Detection

...
(rest of section 4 remains same)
...

---

## 5. System Data Flow Overview

```mermaid
graph TD
    User -->|Query| WisDev[WisDev Agent]
    
    subgraph Planning
        WisDev -->|Questions| User
        WisDev -->|Topic Tree| Queries[Generated Queries]
    end
    
    Queries --> HybridRAG[Hybrid RAG Engine]
    
    subgraph Retrieval
        HybridRAG -->|Keywords| APIs[Academic APIs]
        HybridRAG -->|Vectors| Pinecone
        APIs & Pinecone --> Fusion[RRF Fusion]
    end
    
    Fusion -->|Papers| Synthesis[Synthesis Engine]
    
    subgraph Validation
        Synthesis -->|Draft| HallucinationCheck
        HallucinationCheck -->|Score| Output
    end
    
    Output --> UI[User Interface]
```

---

## 6. Data Strategy & Configuration

### 6.1 Adaptive Chunking Strategy

**Service:** `services/adaptiveChunkingService.ts`

To handle diverse academic papers, chunking is dynamic based on relevance and content density.

| Parameter | Value | Logic |
|-----------|-------|-------|
| **Initial Size** | 2048 tokens | Capture full sections (Abstract, Intro) for context. |
| **Fallback Size** | 512 tokens | Used when granular retrieval is needed (low relevance scores). |
| **Overlap** | 100 tokens | Ensures boundary continuity. |
| **Strategy** | Section-Aware | Respects headers (Methodology, Results) to avoid splitting logical units. |

### 6.2 Vector Strategy (Pinecone)

**Service:** `services/pineconeService.ts`

Vectors are partitioned by domain to improve retrieval precision and query latency.

- **Dimension:** 768d (optimized for `text-embedding-005`).
- **Indexes:** Domain-specific (e.g., `scholarlm-medicine`, `scholarlm-cs`).
- **Metadata:** `paperId`, `year`, `citationCount`, `studyType`.

### 6.3 Prompt Engineering System

**Artifact:** `prompts/academicPrompts.ts`

The system uses a **Persona-Based** prompting architecture to switch context.

| Persona | Key Instruction | Use Case |
|---------|-----------------|----------|
| `ACADEMIC_WRITER` | "Third person passive voice, hedging language" | Drafting |
| `LITERATURE_REVIEW` | "Organize thematically, not chronologically" | Synthesis |
| `METHODOLOGY_EXPERT` | "Evaluate internal/external validity" | Analysis |
| `STATISTICS_INTERPRETER` | "Report exact p-values, effect sizes" | Data Extraction |

---

## 7. Tech Stack Details

| Component | Technology | Reasoning |
|-----------|------------|-----------|
| **LLM Orchestration** | Google GenAI SDK | Native Gemini support, caching features. |
| **Vector DB** | Pinecone | Serverless, high scale. |
| **Caching** | Redis (Upstash) + Firestore | Multi-tier caching for cost/speed balance. |
| **Compute** | Cloud Run (Python) + Vercel | Hybrid compute (Stateless + Long-running). |
| **Frontend** | React 19 + Vite | Latest concurrent features for streaming UI. |

---

*For API details, see [API_REFERENCE.md](./API_REFERENCE.md)*
*For Search internal logic, see [SEARCH_SUBSYSTEM_ARCHITECTURE.md](./SEARCH_SUBSYSTEM_ARCHITECTURE.md)*
