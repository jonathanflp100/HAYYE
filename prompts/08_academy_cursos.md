# HAYYE Academy — cursos

Antes: rodar `supabase/05_academy_cursos.sql` no Supabase.

Regras: profissional aprovado = aluno de qualquer curso. Alunos atuais entram por lista importada e são aprovados sozinhos. Quem não é aluno compra um curso e vira profissional. Cursos gravados liberam conforme o nível no Rewards. Também há cursos de outros professores (vendas, marketing etc.).

## No app do CLIENTE (cole no AI Studio)

```text
Crie o módulo HAYYE Academy no app. Não crie tabelas. Adicione "Academy" na tela Mais (e um atalho na Início para quem é profissional).
- Lista via RPC my_courses(): id, title, slug, subtitle, cover_url, instructor_name, category, unlocked, lock_reason, min_tier_name, price, product_id, lessons_total, lessons_done.
  - Abas por category (Saúde integrativa, Terapias, Vendas, Marketing, Gestão; mostrar só as que existem).
  - Card com capa, professor, barra de progresso (lessons_done / lessons_total).
  - Bloqueado: cadeado e o motivo. lock_reason 'nivel' = "Libera no nível {min_tier_name}" com link para o Rewards; 'compra' = preço + botão "Comprar curso" (adiciona product_id ao carrinho e vai para o checkout); 'nivel_ou_compra' = os dois.
- Página do curso via RPC get_course(p_course_id): descrição, professor, módulos em acordeão e aulas com duração e check de concluída.
  - Aula com video_url: player (YouTube/Vimeo incorporado; outro link abre em nova aba). video_url nulo = aula bloqueada (cadeado). is_preview = selo "Amostra grátis".
  - Botão "Marcar como concluída" chama RPC complete_lesson(p_lesson_id). material_url: botão "Material de apoio" (signed URL do bucket course-materials).
- Depois de comprar um curso, mostrar no "Pedido recebido"/pós-pagamento: "Seu acesso de aluno e o preço profissional são liberados assim que o pagamento for confirmado."
- No Perfil, trocar o botão "Sou profissional de saúde": o texto passa a ser "Já sou aluno(a) da Dra. Maryanne" (mantém o formulário de solicitação manual) e, embaixo, "Ainda não sou aluno(a): conhecer os cursos" levando para a Academy.
```

## No PAINEL ADMIN (cole no AI Studio)

```text
Crie o módulo Academy no painel. Não crie tabelas.
1. Cursos: CRUD de courses (title, slug, subtitle, description, cover_url com upload no bucket content-covers, instructor_name, instructor_bio, category, is_free, min_tier_id (select de reward_tiers, opcional), product_id (select de products, opcional: o curso fica à venda por esse produto), grants_professional (switch "Ser aluno deste curso aprova como profissional", ligado por padrão; desligar em cursos de outros assuntos, como vendas), published, sort_order).
   - Explicar na tela: "Nível = libera ao profissional que alcançar o nível. Produto = qualquer pessoa pode comprar. Pode ter os dois."
   - Atalho "Criar produto de venda" que cria um products com o nome e preço do curso e já liga ao product_id.
2. Conteúdo do curso: CRUD de course_modules e course_lessons (title, description, video_url, duration_min, material_url com upload no bucket course-materials, is_preview, sort_order), com arrastar para reordenar.
3. Alunos: lista de enrollments por curso (nome, e-mail, origem: compra, aluno_importado, nivel, admin, gratis; data) e progresso (lesson_progress). Botão "Matricular aluno" chamando RPC admin_enroll(p_user_id, p_course_id).
4. Importar alunos atuais: tela para colar ou subir um CSV com colunas email, nome, curso. Mostrar prévia, depois chamar RPC admin_import_students(p_rows) com [{ email, full_name, course_title, course_id }]. Mostrar o retorno { imported, approved_now }. Tabela student_roster com busca, mostrando se a pessoa já se cadastrou (matched_user_id).
```

## No SITE público (cole no AI Studio)

```text
Crie a página /cursos (e um bloco na Início) com a vitrine da HAYYE Academy via RPC public_courses(): capa, título, professor, categoria, número de aulas, e um selo: preço (price) com botão "Comprar no app", ou "Libera no nível {min_tier_name}" para cursos de profissionais. Na página /profissionais, explique: "Para ter o preço profissional, basta ser aluno(a) de qualquer curso da Dra. Maryanne. Ainda não é? Conheça os cursos." com link para /cursos.
```
