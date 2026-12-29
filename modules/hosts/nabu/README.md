<p align="center"><img src="../../../assets/hosts/nabu/nabu.png" alt="Nabu" width="320"></p>

# nabu

The LLM server, named for the Mesopotamian god of scribes and wisdom.

**Hardware:** ASUS WS C422 SAGE/10G, Xeon W-2145, 128 GB ECC

| GPU | Memory | Backend |
| --- | --- | --- |
| 2× Tesla P100 | 16 GB HBM2 each | Image models (4claps sd.cpp, CUDA) |
| Radeon RX 7900 XT | 20 GB | Radiance (ROCm) |

## What it runs

- **Radiance:** chat, helper and vision share Qwen4 on the 7900 XT, in a container behind llama-swap
  ([`radiance.nix`](../../llm/radiance.nix))
- **CPU inference:** decision, embedding and reranking through llama.cpp, and English voice messages through
  Whisper Medium.en ([`llm.nix`](llm.nix)).
- **Images:** [Image models](klein.nix) share one on-demand llama-swap group on the P100s.
- **Subtitles:** Qwen4 translates lines from Nisaba over the existing CosmosSubtitles policy ([`subtitles.nix`](subtitles.nix)).
- **Speech:** Kokoro 82M with British Emma on CPU ([`speech.py`](speech.py))

Power limits keep the three cards in budget on a 1200 W supply. The P100s' shroud fan follows their temperature from
the board's fan header.

**Backups:** home, the benchmark records and the previous Qwen voice clip. The model weights can be downloaded again.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)

## Image generation

The `card-p100` group keeps one generator resident for ten idle minutes. A different
model request swaps just this group. MOSS and Chroma put the text encoder on the second P100.
Klein and Z-Image Turbo also use both P100s, so the
single-card checkpoints share the group to avoid competing for the same memory.

| Request ID | Checkpoint | P100s | Steps |
| --- | --- | --- | --- |
| `klein` | FLUX.2 Klein 9B | Both | 4 |
| `zimage` | Z-Image Turbo | Both | 8 |
| `animagine` | Animagine XL 4.0 Opt | First | 28 |
| `animagine31` | Animagine XL 3.1 | First | 28 |
| `noobai` | NoobAI XL 1.1 | First | 28 |
| `anima` | Anima Aesthetic v1.1 | First | 30 |
| `moss` | MOSS-Image SFT Q8 with DMD | Both | 8 |
| `chroma` | Chroma1-HD Q6_K | Both | 30 |
| `realistic-vision` | Realistic Vision v6 B1 with MSE VAE | First | 25 |
| `realvis` | RealVisXL v5 | First | 30 |
| `pony` | Realism Pony v3 VAE | First | 30 |
| `bigasp` | BigASP v2 | First | 30 |
| `lustify` | Lustify v2 | First | 30 |

Rebuild Nabu and then Lugh. Lingering keeps the rootless image owner's manager
available after logout. For Klein the user unit is `klein`, for others it is
`p100-<id>`. Each has a ready path, lease socket and service. If an existing
login missed the new units, run `systemctl --user daemon-reload` and start the
corresponding path, for example `systemctl --user start p100-animagine-ready.path`.
Leave loopback ports 7860 through 7872 free for these containers. The adapter
uses a distinct port per model to avoid returning the previous generator's output.

From Nabu, use the OpenAI images endpoint. The first call includes model loading.

```sh
curl -fsS http://127.0.0.1:8080/v1/images/generations -H 'Content-Type: application/json' \
  -d '{"model":"klein","prompt":"watercolor of a fox in autumn","size":"1024x1024","response_format":"b64_json"}' \
  | jq -er '.data[0].b64_json' | base64 -d > fox.png
```

Check `/running` on port 8080 for residency. Wait for the active generator to
unload before separate GPU tests. The units reuse local weights in
`~/p100-test/models`, excluded from restic. They download nothing at startup.
The [checkpoint manifest](klein/checkpoints.sha256) lists revisions and SHA-256
digests for the SDXL and SD 1.5 files. Review each model's terms before use.
Z-Image Turbo uses the existing `z_image_turbo_bf16.safetensors`,
`qwen_3_4b.safetensors` and `ae.safetensors` files.

The [launcher](klein/serve.sh) records the exact filenames and local image ID. To restore the setup:

- Build the [4claps sdcpp directory](https://github.com/4claps/tesla-p100-comfyui-imagegen/tree/47b651df67e63310dd8973fd6b5d5191203a94dc/sdcpp)
  with rootless Podman, qualifying the CUDA base image with `docker.io/`. Update the launcher with the new image ID.
- Restore the [FP16 diffusion model](https://huggingface.co/unsloth/FLUX.2-klein-9B-GGUF/tree/6db9b2d0479c98795589c94c9beef5cc818c6966),
  [VAE](https://huggingface.co/Comfy-Org/Flux-2-Klein-4B/tree/5b3abca5c0dc1ecd4eaf3340868d09063fc1c965/split_files/vae)
  and [gated Q4_K_M encoder](https://huggingface.co/ponpoke/flux2-klein-9b-uncensored-text-encoder).
  For the original encoder, set `Environment=KLEIN_ENCODER=Qwen3-8B-Q4_K_S.gguf` under `[Service]` in
  `systemctl --user edit klein` before the next load.
