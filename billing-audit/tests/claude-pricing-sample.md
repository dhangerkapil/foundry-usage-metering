# Pricing (test sample)

A made-up page for the parser tests in this repository. It has the structure of Anthropic's pricing
page, which the copy job reads, but its own text, and its models and prices are made up.

## Model pricing

| Model | Base input tokens | 5m cache writes | 1h cache writes | Cache hits and refreshes | Output tokens |
| :---- | :---- | :---- | :---- | :---- | :---- |
| Claude Opus 9.5 | $5 / MTok | $6.25 / MTok | $10 / MTok | $0.50 / MTok<sup>1</sup> | $25 / MTok |
| Claude Opus 9 ([limited availability](https://example.com/notice)) | $6 / MTok | $7.50 / MTok | $12 / MTok | $0.60 / MTok | $30 / MTok |
| Claude Sonnet 4.5 | $3 / MTok | $3.75 / MTok | $6 / MTok | $0.30 / MTok | $15 / MTok |
| Claude Haiku 9.5 (for prompts up to 100,000 tokens) | $0.10 / MTok | $0.125 / MTok | $0.20 / MTok | $0.01 / MTok | $0.50 / MTok |
| Claude Haiku 9.5 (for prompts over 100,000 tokens) | $0.50 / MTok | $0.625 / MTok | $1 / MTok | $0.05 / MTok | $2.50 / MTok |
| Claude Haiku 4.5 | $1 / MTok | $1.25 / MTok | $2 / MTok | $0.10 / MTok | $5 / MTok |

<sup>1</sup> A footnote the parser drops.

## Claude in Microsoft Foundry pricing

| Concept | Details |
| ----- | ----- |
| **CCU price** | $0.01 USD per CCU (made up for this sample) |

### Inference geography

Azure deployments can use the US Data Zone Standard deployment type. That choice applies the same 1.1x pricing multiplier.

## Feature-specific pricing

### Data residency pricing

For Claude 4.6 and later models, asking for US-only inference incurs a 1.1x multiplier on every token price in this sample.

### Fast mode pricing

| Model | Input | Output |
| ----- | ----- | ----- |
| Claude Opus 9.5 | $10 USD / MTok | $50 USD / MTok |

### Batch processing

Not read by the parser.
