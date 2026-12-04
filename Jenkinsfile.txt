// CI/CD for the Jidoka platform.
// Agent requirements: docker, python3 (+venv), helm, kubectl, trivy, curl.
// Credentials: 'k3s-kubeconfig' (Secret file) - kubeconfig for the target cluster.
pipeline {
    agent any

    options {
        timestamps()
        timeout(time: 30, unit: 'MINUTES')
        disableConcurrentBuilds()
        buildDiscarder(logRotator(numToKeepStr: '20'))
    }

    parameters {
        booleanParam(name: 'RUN_CHAOS', defaultValue: false, description: 'Run the chaos suite after deploying')
        booleanParam(name: 'SKIP_DEPLOY', defaultValue: false, description: 'Build, test and scan only')
    }

    environment {
        REGISTRY   = 'localhost:5000'
        APP_NS     = 'jidoka'
        SYS_NS     = 'jidoka-system'
        KUBECONFIG = credentials('k3s-kubeconfig')
    }

    stages {
        stage('Version') {
            steps {
                script {
                    def sha = sh(returnStdout: true, script: 'git rev-parse --short HEAD').trim()
                    env.IMAGE_TAG = "${env.BUILD_NUMBER}-${sha}"
                    currentBuild.displayName = "#${env.BUILD_NUMBER} ${sha}"
                }
            }
        }

        stage('Lint & Unit Test') {
            steps {
                sh 'make venv lint'
                sh 'make test'
                sh 'helm lint helm/jidoka-app helm/remediator'
            }
            post {
                always { junit allowEmptyResults: true, testResults: 'reports/*.xml' }
            }
        }

        stage('Build Images') {
            steps {
                sh 'make build REGISTRY=$REGISTRY TAG=$IMAGE_TAG'
            }
        }

        stage('Security Scan') {
            parallel {
                stage('Trivy: images') {
                    steps {
                        sh '''
                          for img in jidoka-app jidoka-remediator; do
                            trivy image --exit-code 1 --severity CRITICAL,HIGH --ignore-unfixed \
                              --format table "$REGISTRY/$img:$IMAGE_TAG"
                          done
                        '''
                    }
                }
                stage('Trivy: IaC') {
                    steps {
                        // Misconfigurations in Helm charts, Dockerfiles and manifests
                        sh 'trivy config --exit-code 1 --severity CRITICAL,HIGH helm/ app/ remediator/'
                    }
                }
                stage('Bandit: SAST') {
                    steps {
                        sh '.venv/bin/bandit -r app remediator -x "*/tests/*" -ll'
                    }
                }
            }
        }

        stage('Push') {
            when { expression { !params.SKIP_DEPLOY } }
            steps {
                sh 'make push REGISTRY=$REGISTRY TAG=$IMAGE_TAG'
            }
        }

        stage('Deploy') {
            when { expression { !params.SKIP_DEPLOY } }
            steps {
                script {
                    // Remember the last good revisions so a failed smoke test can roll back.
                    env.PREV_APP_REV = sh(returnStdout: true, script:
                        "helm history jidoka-app -n $APP_NS --max 1 -o json 2>/dev/null | jq -r '.[0].revision // 0' || echo 0").trim()
                    env.PREV_SYS_REV = sh(returnStdout: true, script:
                        "helm history remediator -n $SYS_NS --max 1 -o json 2>/dev/null | jq -r '.[0].revision // 0' || echo 0").trim()
                    env.DEPLOY_STARTED = 'true'
                }
                // --atomic: Helm itself rolls back if the release never becomes ready
                sh '''
                  helm upgrade --install remediator helm/remediator -n $SYS_NS --create-namespace \
                    --set image.repository=$REGISTRY/jidoka-remediator --set image.tag=$IMAGE_TAG \
                    --atomic --wait --timeout 5m
                  helm upgrade --install jidoka-app helm/jidoka-app -n $APP_NS --create-namespace \
                    --set image.repository=$REGISTRY/jidoka-app --set image.tag=$IMAGE_TAG \
                    --atomic --wait --timeout 5m
                '''
            }
        }

        stage('Smoke Test') {
            when { expression { !params.SKIP_DEPLOY } }
            steps {
                sh '''
                  kubectl -n $APP_NS rollout status deploy/jidoka-app --timeout=120s
                  kubectl -n $SYS_NS rollout status deploy/remediator --timeout=120s
                  kubectl -n $APP_NS run smoke-$BUILD_NUMBER --rm -i --restart=Never \
                    --image=curlimages/curl:8.10.1 -- \
                    sh -c 'curl -sf --retry 5 --retry-connrefused http://jidoka-app/health &&
                           curl -sf http://jidoka-app/ | grep -q "$0"' "$IMAGE_TAG"
                '''
            }
        }

        stage('Chaos Suite') {
            when { expression { params.RUN_CHAOS && !params.SKIP_DEPLOY } }
            steps {
                sh 'python3 chaos/chaos_runner.py --output reports/chaos'
            }
            post {
                always { archiveArtifacts allowEmptyArchive: true, artifacts: 'reports/chaos/*' }
            }
        }
    }

    post {
        failure {
            script {
                if (env.DEPLOY_STARTED == 'true') {
                    echo 'Pipeline failed after deploy started - rolling back to the previous revisions'
                    if (env.PREV_APP_REV && env.PREV_APP_REV != '0') {
                        sh "helm rollback jidoka-app ${env.PREV_APP_REV} -n $APP_NS --wait || true"
                    }
                    if (env.PREV_SYS_REV && env.PREV_SYS_REV != '0') {
                        sh "helm rollback remediator ${env.PREV_SYS_REV} -n $SYS_NS --wait || true"
                    }
                }
            }
        }
        always {
            sh 'docker image prune -f || true'
        }
    }
}
