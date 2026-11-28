# Helm

As quatro etapas estão desabilitadas no [manifesto da pipeline](../pipeline.yaml).

| Etapa | Destino dos futuros valores |
| --- | --- |
| Rancher | `helm/rancher/` |
| Argo CD | `helm/argocd/` |
| Grafana e Prometheus | `helm/monitoring/` |
| Aplicação | `helm/application/` |

Ao implementar uma etapa, fixar o chart e a versão, executar `helm upgrade --install` com namespace explícito, `--wait` e timeout. Definir tratamento de falha e rollback conforme o chart. Planejar a origem dos segredos e qualquer exposição de rede antes da instalação.
