#!/usr/bin/env python3
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

import yaml


def main():
    parser = argparse.ArgumentParser(description='Verify the pinned chart, private OTLP Service, and native Alloy configuration without cluster access.')
    parser.add_argument('--chart', type=Path, required=True)
    parser.add_argument('--helm', default='helm')
    parser.add_argument('--alloy', default='alloy')
    args = parser.parse_args()
    platform = Path(__file__).resolve().parents[2] / 'platform' / 'observability'
    pin = json.loads((platform / 'chart.json').read_text())
    if hashlib.sha256(args.chart.read_bytes()).hexdigest() != pin['sha256']:
        raise ValueError('Chart checksum differs from the reviewed pin')
    version = subprocess.run([args.alloy, '--version'], check=True, capture_output=True, text=True).stdout
    if f"v{pin['alloy_version']}" not in version.split():
        raise ValueError('Use the chart-matching Alloy binary recorded in chart.json')
    values = [
        '--values', str(platform / 'values.yaml'),
        '--set', 'cluster.name=validation',
        '--set', 'destinations.warehouse.url=http://warehouse.invalid:4318',
        '--set', 'destinations.warehouse.tls.insecure=true',
    ]
    subprocess.run([args.helm, 'lint', str(args.chart), '--kube-version', '1.36.6', *values], check=True, timeout=60)
    rendered = subprocess.run([
        args.helm, 'template', 'observability', str(args.chart),
        '--namespace', 'observability-system', '--kube-version', '1.36.6', *values,
    ], check=True, capture_output=True, text=True, timeout=60).stdout
    documents = [document for document in yaml.safe_load_all(rendered) if isinstance(document, dict)]
    validate_otlp_service(documents)
    with tempfile.TemporaryDirectory(prefix='observability-validate-') as directory:
        validated = 0
        for document in documents:
            if document.get('kind') != 'ConfigMap':
                continue
            for name, content in document.get('data', {}).items():
                if name.endswith('.alloy'):
                    config = Path(directory) / 'config.alloy'
                    config.write_text(content)
                    subprocess.run([args.alloy, 'validate', str(config)], check=True, timeout=60)
                    validated += 1
                    print(f"Validated {document['metadata']['name']} with Alloy {pin['alloy_version']}")
        if not validated:
            raise ValueError('Chart rendered no Alloy configurations to validate')


def validate_otlp_service(documents):
    services = [
        document['spec'] for document in documents
        if document.get('kind') == 'Service'
        and document['metadata']['name'] == 'observability-otlp'
        and document['metadata'].get('namespace') == 'observability-system'
    ]
    if len(services) != 1:
        raise ValueError('Expected one observability-otlp Service in observability-system')
    service, = services
    if service.get('type') != 'ClusterIP' or service.get('externalIPs') or service.get('clusterIP') == 'None':
        raise ValueError('OTLP Service must use a private, non-headless ClusterIP')
    ports = {
        (port['name'], port['port'], port['targetPort'], port['protocol'])
        for port in service['ports']
    }
    if ports != {('otlp-grpc', 4317, 4317, 'TCP'), ('otlp-http', 4318, 4318, 'TCP')}:
        raise ValueError('OTLP Service must expose only TCP 4317 (gRPC) and 4318 (HTTP)')
    collectors = [
        document['spec'] for document in documents
        if document.get('kind') == 'Alloy'
        and service['selector'].items() <= document['spec']['controller'].get('podLabels', {}).items()
    ]
    if len(collectors) != 1:
        raise ValueError('OTLP Service must select only the application Alloy collector')
    collector, = collectors
    if collector.get('service', {}).get('enabled') is not False:
        raise ValueError('Application Alloy must not expose its default admin Service')
    extra_ports = {(port['port'], port['targetPort']) for port in collector['alloy']['extraPorts']}
    if extra_ports != {(4317, 4317), (4318, 4318)}:
        raise ValueError('The application Alloy collector must expose both OTLP container ports')
    for field in ('requests', 'limits'):
        memory = collector['alloy']['resources'][field]['memory']
        if not re.fullmatch(r'[1-9][0-9]*[KMGTPE]i', str(memory)):
            raise ValueError(f'Application Alloy memory {field} must use a Kubernetes binary quantity, such as 256Mi; got {memory!r}')


if __name__ == '__main__':
    main()
