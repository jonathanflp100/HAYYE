# App PWA — Fase 3 (Meu cuidado, Conteúdos e Histórias)

Cole no MESMO app, um prompt por vez.

## 3a — Meu cuidado

```text
Crie o módulo Meu cuidado. Conteúdo educativo, sem diagnóstico nem prescrição.
- Primeiro acesso: tela de consentimento específico para dados de saúde (texto claro, checkbox obrigatório). Ao aceitar, insert em consent_records { consent_type: 'dados_saude', granted: true, version: 'v1' }. Sem esse consentimento, não mostrar o questionário.
- Questionário: buscar o questionário ativo em questionnaires (questions = jsonb com id, label, type 'single'|'multi'|'text'|'number'|'scale', options). Renderizar em etapas com barra de progresso. Salvar em questionnaire_responses { questionnaire_id, answers jsonb }.
- Ao concluir: mensagem "Seu perfil foi enviado. Nossa equipe vai preparar seu plano" + convite opcional para avaliação no HAYYE Care (botão Agora não sempre visível).
- Plano: card "Seu plano personalizado" de care_plans (status 'ativo') e itens de care_plan_items (title, icon, target, unit, frequency). Ex.: Beber água 6 de 8 copos.
- "Minhas metas": para cada item, progresso de hoje somando habit_logs do dia; botão + registra insert em habit_logs { care_plan_item_id, value }.
- Lembretes: tabela reminders (title, time, days, active), criar/editar/desligar. Agendar notificação local do PWA quando o usuário permitir notificações.
- Histórico semanal em gráfico simples (recharts).
- Aviso fixo no rodapé: "Conteúdo educativo. Em caso de sintomas ou dúvidas sobre tratamento, procure um profissional. Em urgência, ligue 192."
- Atualizar o card "Seu acompanhamento" da Início com o progresso real.
```

## 3b — Conteúdos e Histórias

```text
Parte 1 — Conteúdos ("Aprenda com a HAYYE"):
- Tabela contents (published = true): title, cover_url, description, category, kind ('video','aula','receita','material'), duration_min, youtube_url, body, created_at.
- Abas por categoria, busca, cards com capa e duração. Detalhe: player do YouTube incorporado (youtube-nocookie) ou texto/receita.
- Mostrar "Conteúdos para você" na Início com os 5 mais recentes.

Parte 2 — Histórias HAYYE:
- Galeria lendo a view testimonials_public (já filtra aprovadas, sem dados pessoais): texto, foto ou vídeo, produto relacionado, nome conforme display_mode ('nome','iniciais','anonimo'). Filtros por categoria e produto. Destaques (is_featured) em carrossel.
- Botão Compartilhar meu resultado: formulário com título, relato, produto (opcional), categoria, período, foto/vídeo opcional (upload no bucket privado 'testimonials/{user_id}/'), como quer aparecer, e DOIS consentimentos separados: consent_app (obrigatório, exibir no app) e consent_ads (opcional, publicidade externa). Insert com status 'pendente'.
- Tela "Minhas histórias" com status (pendente, aprovado, reprovado, ajuste solicitado + moderation_note) e botão Solicitar retirada (RPC request_testimonial_removal(p_id)). Mídias: gerar signed URL do bucket testimonials.
- Botão Denunciar em cada história: insert em testimonial_reports { testimonial_id, reason }.
- Aviso em toda a galeria: "Experiências individuais. Resultados variam e não substituem avaliação profissional."
```
