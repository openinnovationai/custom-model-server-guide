# Custom Model Server Examples

## Prerequisites

- `make` or `cmake`
- `docker` runtime
- internet connection


## Build Custom vLLM Model Server

```bash
make build-vllm
```


## Build Custom SGLang Model Server

```bash
make build-sglang
```

## Getting Help

```bash
make help 

# OR 

make
```

## Onboard the Built Image to OICM

Push the image to a registry the OICM cluster can pull from, set its reference
in the matching definition, then register it:

```bash
docker tag oicm/vllm:0.19.0 registry.example.com/oicm/vllm:0.19.0
docker push registry.example.com/oicm/vllm:0.19.0

cd ../onboarding
cp .env.example .env    # OICM credentials
# set DEVICES in examples/vllm/model-server.env to the pushed image
./oicm-model-server.sh validate -f examples/vllm/model-server.env
./oicm-model-server.sh onboard  -f examples/vllm/model-server.env
```

See [../onboarding/README.md](../onboarding/README.md) for details.
