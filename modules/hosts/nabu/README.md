<p align="center"><img src="../../../assets/hosts/nabu/nabu.png" alt="Nabu" width="320"></p>

# nabu

The LLM server, named for the Mesopotamian god of scribes and wisdom.

**Hardware:** ASUS WS C422 SAGE/10G, Xeon W-2145, 128 GB ECC

| GPU | Memory | Backend |
| --- | --- | --- |
| 2× Tesla P100 | 16 GB HBM2 each | 404 Engine (CUDA) |
| Radeon RX 7900 XT | 20 GB | Radiance (ROCm) |

## What it runs

- **Radiance:** chat, helper and vision share Qwen4 on the 7900 XT, in a container behind llama-swap
  ([`radiance.nix`](../../llm/radiance.nix))
- **CPU inference:** decision, embedding and reranking through llama.cpp, and English voice messages through
  Whisper Medium.en ([`llm.nix`](llm.nix)).
- [404 Engine](engine404.nix) serves SC117's abliterated Qwen4 for comparison with Radiance.
- **Subtitles:** Qwen4 translates lines from Nisaba over the existing CosmosSubtitles policy ([`subtitles.nix`](subtitles.nix)).
- **Speech:** Kokoro 82M with British Emma on CPU ([`speech.py`](speech.py))

Power limits keep the three cards in budget on a 1200 W supply. The P100s' shroud fan follows their temperature from
the board's fan header.

**Backups:** home, the benchmark records and the previous Qwen voice clip. The model weights can be downloaded again.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)

## Comparing 404 Engine and Radiance

Use `engine404` for the P100 pair and `main` for the Radeon. Both accept a 262,144-token context.
404 runs one text conversation at a time. It uses SC117's abliterated UD-Q4_K_XL weights,
while Radiance uses OpenUncensored's Qwen4 and still handles images as input.
A comparison measures both the engine and the weights.

The two shards in `/models/404/models` come from
[SC117's pinned revision](https://huggingface.co/SC117/Qwen4-35B-A3B-abliterated-UD-GGUF/tree/4506910f25535c114bb2139213518677e6c1335e/UD-Q4_K_XL).
Verify both against the QWEN4_ABL_FILES hashes in
[404's installer](https://github.com/junkgpulab/404-engine/blob/0f4721a56e7d3a05fc090ef14c176bc1713f2acb/setup.sh).
Keep them readable by the models group. Nix builds the server and kernels separately.

Rebuild Nabu and Lugh. On the first switch, let any image generation finish and release
both cards. Reload the old image owner's user manager with `systemctl --user daemon-reload`.
The image weights can stay on disk. The 404 server loads independently of Radiance.
Check `journalctl -u engine404` and wait for `curl -fsS http://127.0.0.1:8093/health`
before testing both routes on Nabu.

```sh
for model in main engine404; do
  curl -fsS http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
    -d "{\"model\":\"$model\",\"messages\":[{\"role\":\"user\",\"content\":\"Write a Python palindrome test.\"}],\"temperature\":0,\"max_tokens\":512}"
done
```
