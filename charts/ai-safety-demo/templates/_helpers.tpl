{{/*
Bucket used by the chart. Falls back to the SeaweedFS bucket.
*/}}
{{- define "ai-safety-demo.bucket" -}}
{{- .Values.seaweedfs.bucket -}}
{{- end -}}
