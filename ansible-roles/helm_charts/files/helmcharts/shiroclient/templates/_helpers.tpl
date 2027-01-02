{{/* vim: set filetype=mustache: */}}
{{/*
Expand the name of the chart.
*/}}
{{- define "shiroclient.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "shiroclient.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "shiroclient.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "shiroclient.labels" -}}
app.kubernetes.io/name: {{ include "shiroclient.name" . }}
helm.sh/chart: {{ include "shiroclient.chart" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "shiroclient.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "shiroclient.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
The name of the object that holds the gateway config (shiroclient.yaml,
fabric-client.yaml, and config.json.b64 and phylum.zip when set): the
deprecated ConfigMap sdk.configMapName when set, else the Secret
sdk.secretName. Both empty: the init container fetches the config from S3.
*/}}
{{- define "shiroclient.configName" -}}
{{- .Values.sdk.configMapName | default .Values.sdk.secretName -}}
{{- end }}

{{/*
Not empty when this release serves the voting portal. Only a gateway does: the
cli pod runs no server.
*/}}
{{- define "shiroclient.votePortal" -}}
{{- if and .Values.votePortal.enabled (eq .Values.runMode "gateway") -}}true{{- end -}}
{{- end }}

{{/*
fabric.client-mode, empty for the image's default. The portal's audit reads
transactions through the peer's Gateway service, so the portal needs "gateway".
*/}}
{{- define "shiroclient.clientMode" -}}
{{- .Values.sdk.clientMode | default (ternary "gateway" "" (eq (include "shiroclient.votePortal" .) "true")) -}}
{{- end }}
