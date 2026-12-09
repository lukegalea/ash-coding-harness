# Model registry 

`harness/config/models.exs` lists the models a run can use, by key (`default`, `sonnet-5-5`, `qwen38-2400b`, `deepseek-v41-flash`). Point a run at one with `HARNESS_MODEL_KEY=<key>`; a cloud key is refused unless the run's environment also sets `HARNESS_CLOUD_APPROVED=openrouter`, and the API key comes only from the variable the entry names (`OPENROUTER_API_KEY`). The bench label, journal cost (`model_calls.cost_micro_usd`), served provider and cloud fingerprint all follow the key. Estimate an arm before firing it: `mix harness.model.cost sonnet-5-5 --guard 40`.
