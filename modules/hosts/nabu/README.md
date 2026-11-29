<p align="center"><img src="../../../assets/hosts/nabu/nabu.png" alt="Nabu" width="320"></p>

# nabu

The LLM server, named for the Mesopotamian god of scribes and wisdom.

**Hardware:** ASUS WS C422 SAGE/10G, Xeon W-2145, 128 GB ECC

| GPU | Memory | Backend |
| --- | --- | --- |
| 2× Tesla P100 | 16 GB HBM2 each | CUDA (Kmic-68's P100 fork of llama.cpp) |
| Radeon RX 7900 XT | 20 GB | ROCm |
| Arc Pro B50 | 16 GB | SYCL |

## What it runs

- **llama.cpp on llama-swap:** the main model on the P100 pair, with helper, vision, speech, transcription, embedding and
  reranking models spread across the other cards ([`llm.nix`](llm.nix))
- **Speech:** Qwen3-TTS with a cloned voice ([`speech.py`](speech.py))
- **Images:** Qwen-Image on the 7900 XT, swapping with the main model

Power limits keep the four cards near 690 W on a 1200 W supply. The P100s' shroud fan follows their temperature from
the board's fan header.

**Backups:** home, the benchmark records and the voice clip. The model weights can be downloaded again.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)
