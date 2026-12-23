# ScholarLM Architecture Changes: Deployed → Prototype

This document summarizes the architectural evolution from the **deployed production version** (Firebase-hosted) to the **current local prototype**.

**Last Updated:** January 31, 2026

---

## Summary of Changes

| Aspect | Deployed Version | Current Prototype |
|--------|------------------|-------------------|
| **Mode** | Production (subscription enforced) | Prototype (all features unlocked) |
| **AI Backend** | Gemini API only | Gemini + Ollama (local LLM) |
| **Compute** | Vercel Serverless | Railway FastAPI + Vercel |
| **Database** | Firebase Firestore only | Firestore + Supabase (pgvector) |
| **Features** | Tier-gated | All enabled for testing |
| **Components** | ~35 components | 353 components |
| **Services** | ~30 services | 252 services |

---

## 1. Core Architecture Changes

### 1.1 Compute Layer

**Before (Deployed):**

```
User → Vercel Frontend → Gemini API (direct)
                       → Academic APIs (direct)
```

**After (Prototype):**

```
User → Vite Dev Server → Railway FastAPI Backend → Gemini API
                       → Ollama (local LLM)       → Supabase (pgvector)
                       → Academic APIs
```

**Key Changes:**

- ✅ Added **Railway Python compute service** for PDF processing and embeddings
- ✅ Added **Ollama integration** for local LLM inference
- ✅ Added **Supabase** with pgvector for semantic search
- ✅ Implemented **dual compute mode** (local/cloud switch)

### 1.2 AI Model Routing

**Before:**

- All AI calls → Gemini Flash (single model)

**After:**

- `aiConfig.ts` — Centralized model selection
- `aiRouter.ts` — Routes between local/cloud models
- `smartModelRouter.ts` — Task-complexity-based routing
- `localLLMService.ts` — Ollama integration

**Model Strategy:**

```
Free tier     → gemini-2.5-flash only
Pro tier      → gemini-2.5-flash (forced, for profitability)
Advanced tier → gemini-3-pro (capped at 50/day)
Local mode    → Ollama (no API costs)
```

### 1.3 Feature Flags System

**Before:**

- Hardcoded tier checks scattered across components

**After:**

- `lib/appFeatures.ts` — Centralized feature flags
- `lib/featureTiers.ts` — Subscription tier definitions
- `PROTOTYPE_MODE` constant — Unlocks all features for testing
- `FeatureGate.tsx` — Component-level feature gating

---

## 2. New Components (16 Added)

| Component | Purpose |
|-----------|---------|
| `BatchAnalysis.tsx` | Bulk paper analysis workflow |
| `GrantCopilotPage.tsx` | Grant writing assistant |
| `HypothesisTester.tsx` | Research hypothesis evaluation |
| `JournalClubModal.tsx` | Paper discussion prep |
| `OnboardingTour.tsx` | New user walkthrough |
| `PersonalCitationNetwork.tsx` | User's citation graph |
| `PricingModal.tsx` | Subscription tier selection |
| `QualityModeSelector.tsx` | Fast/Balanced/Quality toggle |
| `QuickPreview.tsx` | Paper hover preview |
| `RelatedKeywords.tsx` | Keyword suggestions |
| `ResearchCopilot.tsx` | AI research assistant |
| `ResearchQuestionGenerator.tsx` | RQ generation from topics |
| `ResearchTimeline.tsx` | Research history visualization |
| `ResearchTimer.tsx` | Pomodoro focus timer |
| `ScreeningPage.tsx` | Systematic review screening |
| `DevTools.tsx` | Developer debugging panel |

---

## 3. New Services (21 Added)

| Service | Purpose |
|---------|---------|
| `aiConfig.ts` | Model configuration |
| `aiProvider.ts` | AI provider abstraction |
| `aiRouter.ts` | Model routing logic |
| `costOptimization.ts` | API cost tracking & caching |
| `discoveryService.ts` | Paper discovery algorithms |
| `embeddingsService.ts` | TensorFlow.js browser embeddings |
| `errorReporting.ts` | Error collection |
| `errorUtils.ts` | Error handling utilities |
| `feedbackService.ts` | User feedback collection |
| `grantService.ts` | Grant writing AI |
| `hypothesisService.ts` | Hypothesis evaluation |
| `journalClubService.ts` | Journal club prep |
| `localLLMService.ts` | Ollama integration |
| `methodologyService.ts` | Methodology extraction |
| `methodologyTaggingService.ts` | Method tagging |
| `promptOptimizationService.ts` | Prompt caching |
| `relevanceService.ts` | Paper relevance scoring |
| `reproducibilityService.ts` | Reproducibility scoring |
| `sharedCacheService.ts` | Cross-user Firestore cache |
| `smartModelRouter.ts` | Complexity-based model selection |
| `summaryCacheService.ts` | AI summary caching |

---

## 4. Database Evolution

### 4.1 Firestore (Deployed)

```
users/
  {uid}/
    savedPapers/
    searchHistory/
    preferences/
```

### 4.2 Added: Supabase (Prototype)

```sql
-- Paper embeddings table (pgvector)
CREATE TABLE paper_embeddings (
  id UUID PRIMARY KEY,
  paper_id TEXT NOT NULL,
  embedding VECTOR(768),
  chunk_index INTEGER,
  created_at TIMESTAMP
);

-- Shared cache table
CREATE TABLE shared_cache (
  key TEXT PRIMARY KEY,
  value JSONB,
  created_at TIMESTAMP,
  ttl_seconds INTEGER
);
```

---

## 5. Quality Mode System

**New feature for search quality control:**

| Mode | Tier Required | Features |
|------|---------------|----------|
| **Fast** | Free | No AI verification, max 10 papers |
| **Balanced** | Pro | Batch relevance check, snowball depth 3 |
| **Quality** | Pro | Deep analysis, snowball depth 5, max 20 papers |

**Implementation:**

- `QualityModeSelector.tsx` — UI toggle
- `lib/featureTiers.ts` — Mode definitions
- `focusEngine.ts` — Mode-aware search execution

---

## 6. Cost Optimization Layer

**New in Prototype:**

```typescript
// costOptimization.ts
- PersistentCache<T> — IndexedDB-backed cache with TTLs
- embeddingCache — 30-day embedding cache
- summaryCache — 7-day AI summary cache
- searchCache — 24-hour search results cache
- Semantic deduplication — Skip similar queries (>0.85 cosine)
- Batch processing queue — Background task scheduling
```

**Cost Tracking:**

```typescript
const COSTS = {
  'gemini-2.5-flash-input': 0.000075,   // $/1K tokens
  'gemini-2.5-flash-output': 0.0003,
  'embedding-gecko-001': 0.00001
};
```

---

## 7. API Layer Changes

### 7.1 Vercel API Routes (New)

```
api/
├── v1/
│   ├── search/focus.ts      # Main search endpoint
│   ├── papers/[id].ts       # Paper lookup
│   ├── synthesis/review.ts  # Literature review
│   ├── synthesis/summary.ts # Paper summary
│   ├── rag/index.ts         # Index paper
│   ├── rag/query.ts         # RAG query
│   └── compute/embed.ts     # Embedding proxy
└── health.ts                # Health check
```

### 7.2 Python Compute Service (New)

```
compute/
├── main.py                  # FastAPI app
│   ├── GET  /health
│   ├── POST /extract-pdf
│   ├── POST /embed
│   └── POST /chunk-and-embed
└── requirements.txt
```

---

## 8. Local Development Changes

### 8.1 New Scripts

```json
{
  "dev:local": "cross-env VITE_COMPUTE_MODE=local VITE_SUBSCRIPTION_TIER=pro vite",
  "dev:cloud": "cross-env VITE_COMPUTE_MODE=cloud VITE_SUBSCRIPTION_TIER=enterprise vite",
  "build:prod": "cross-env NODE_ENV=production VITE_COMPUTE_MODE=cloud vite build"
}
```

### 8.2 New Environment Variables

```env
# New in Prototype
VITE_COMPUTE_MODE=local|cloud
VITE_SUBSCRIPTION_TIER=free|pro|enterprise
COMPUTE_SERVICE_URL=https://your-railway-app.railway.app

# Supabase
SUPABASE_URL=
SUPABASE_ANON_KEY=
SUPABASE_SERVICE_ROLE_KEY=
```

---

## 9. Dependency Changes

| Dependency | Deployed | Prototype | Change |
|------------|----------|-----------|--------|
| `react` | 18.x | 19.2 | Major upgrade |
| `@google/genai` | — | 1.27+ | Added |
| `@supabase/supabase-js` | — | 2.87+ | Added |
| `@dnd-kit/*` | — | 6.3+ | Added (drag & drop) |
| `react-force-graph-2d` | — | 1.29+ | Added (citation network) |
| `pdfjs-dist` | — | 5.4+ | Added |

---

## 10. Migration Checklist

To migrate from deployed to prototype:

1. **Environment Variables**
   - [ ] Add `VITE_COMPUTE_MODE`
   - [ ] Add `VITE_SUBSCRIPTION_TIER`
   - [ ] Add Supabase credentials
   - [ ] Add Railway compute URL

2. **Database**
   - [ ] Run Supabase migrations
   - [ ] Enable pgvector extension

3. **Backend**
   - [ ] Deploy Python service to Railway
   - [ ] Configure health checks

4. **Feature Flags**
   - [ ] Set `PROTOTYPE_MODE = false` for production
   - [ ] Configure tier-based feature access

---

## Architecture Diagram

```mermaid
flowchart TD
    subgraph Client["Browser (Prototype)"]
        UI[React 19 App]
        Cache[(IndexedDB)]
        Features[Feature Flags]
    end
    
    subgraph Cloud["Cloud Services"]
        Vercel[Vercel API Routes]
        Railway[Railway Python]
        Gemini[Gemini API]
    end
    
    subgraph Data["Data Layer"]
        Firestore[(Firestore)]
        Supabase[(Supabase pgvector)]
    end
    
    subgraph Local["Local Development"]
        Ollama[Ollama LLM]
        Vite[Vite Dev Server]
    end
    
    UI --> Features
    UI --> Cache
    UI --> Vercel
    UI --> Vite
    
    Vercel --> Gemini
    Vercel --> Railway
    Railway --> Supabase
    
    Vite --> Ollama
    
    UI --> Firestore
```

---

*This document should be updated when significant architectural changes are made.*
