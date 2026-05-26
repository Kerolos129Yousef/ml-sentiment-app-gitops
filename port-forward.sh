#!/bin/bash

echo "Starting port-forwards..."

kubectl port-forward svc/kube-prometheus-stack-prometheus 9090:9090 -n monitoring &
kubectl port-forward svc/kube-prometheus-stack-grafana 3001:80 -n monitoring &
kubectl port-forward svc/ml-sentiment-app 8080:80 -n default &
kubectl port-forward svc/argocd-server 9050:443 -n argocd &

echo "All port-forwards started."

wait
