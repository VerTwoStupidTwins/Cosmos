<p align="center"><img src="../../../assets/hosts/nabu/nabu.png" alt="Nabu" width="320"></p>

# nabu

The LLM server, named for the Mesopotamian god of scribes and wisdom.

**Hardware:** ASUS WS C422 SAGE/10G, Xeon W-2145, 128 GB ECC

| GPU | Memory | Backend |
| --- | --- | --- |
| 2× Tesla P100 | 16 GB HBM2 each | 404 Engine (CUDA) |
| Radeon RX 7900 XT | 20 GB | Radiance (ROCm) |

## What it runs

- **Radiance:** Mistral 5 Nano Heretic handles vision and helper requests on the 7900 XT, in a container behind llama-swap
  ([`radiance.nix`](../../llm/radiance.nix))
- **CPU inference:** decision, embedding and reranking through llama.cpp, and English voice messages through
  Whisper Medium.en ([`llm.nix`](llm.nix)).
- [404 Engine](engine404.nix) serves SC117's abliterated Qwen4 for text and tools.
- **Subtitles:** Qwen4 translates lines from Nisaba over the existing CosmosSubtitles policy ([`subtitles.nix`](subtitles.nix)).
- **Speech:** Kokoro 82M with British Emma on CPU ([`speech.py`](speech.py))

Power limits keep the three cards in budget on a 1200 W supply. The P100s' shroud fan follows their temperature from
the board's fan header.

**Backups:** home, the benchmark records and the previous Qwen voice clip. The model weights can be downloaded again.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)

## Local model routing

Use the OpenAI-compatible endpoint on port 8080. For `main`, the [local router](main-router.py) sends
text chats to SC117 on the P100s. If any message includes an image, Mistral receives the whole conversation,
including later turns while the image remains in history. Both paths stay on Nabu.

| Model name | Backend | Capacity |
| --- | --- | --- |
| `engine404`, `qwen4-35b` | SC117 UD-Q4_K_XL on 404 | Four RAM-backed slots of 256K, 128K, 64K and 64K |
| `nano`, `vision`, `helper` | Mistral 5 Nano Heretic IQ8R on Radiance | One 256K sequence |

The engines assign slots internally. A 512K primary pushed zram usage to about 21 GiB during loading.
With a 256K primary and both models generating, about 30 GiB of RAM remained available.

Keep `/models/mistral-5-nano-heretic/mistral-5-nano-heretic-iq8r-rtn.rad` readable by Radiance.
The two shards in `/models/404/models` come from
[SC117's pinned revision](https://huggingface.co/SC117/Qwen4-35B-A3B-abliterated-UD-GGUF/tree/4506910f25535c114bb2139213518677e6c1335e/UD-Q4_K_XL).
Verify both against the QWEN4_ABL_FILES hashes in
[404's installer](https://github.com/junkgpulab/404-engine/blob/0f4721a56e7d3a05fc090ef14c176bc1713f2acb/setup.sh).
Keep them readable by the models group. Nix builds the server and kernels separately.

After rebuilding Nabu, check that port 8093 reports `loaded: true` and port 8092 reports `nano` resident.
Use `journalctl -u engine404 -u podman-radiance -u main-router` to diagnose startup or routing errors.

```sh
for model in main helper vision; do
  curl -fsS http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
    -d "{\"model\":\"$model\",\"messages\":[{\"role\":\"user\",\"content\":\"Write a Python palindrome test.\"}],\"temperature\":0,\"max_tokens\":512}"
done
```
