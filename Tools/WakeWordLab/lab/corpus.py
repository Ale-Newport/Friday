"""Texts of the wake-word corpus.

Pronunciation *families* are elicited from the synthesisers by spelling, not searched for as words: an English voice
reading "Jarvis" gives /ˈdʒɑːrvɪs/, a Spanish voice reading "Jarvis" gives the Spanish jota /ˈxaɾβis/, "Yarvis" gives
/ˈʝaɾβis/ (what many Spanish speakers produce when they aim at the English J), "Jarbis" the b-for-v merger, and so on.
"""

from __future__ import annotations

# --- Positives ---------------------------------------------------------------------------------------------------

# How a voice of each language is asked to say the name. Every spelling is a pronunciation family a Spanish speaker
# produces when saying "Jarvis".
SPELLINGS_ES = ["Jarvis", "Yarvis", "Yárvis", "Jarbis", "Yarbis", "Llarvis", "Járvis", "Dyarvis"]
SPELLINGS_EN = ["Jarvis", "Jarvis", "Yarvis", "Jarbis"]   # English voices: mostly the English word

# Wake-word shapes: the name alone, with "hey"/"oye" in front, with intonation marks.
WAKE_FORMS_ES = ["{w}", "{w}.", "¿{w}?", "¡{w}!", "Hey {w}", "Hey, {w}", "Oye {w}", "Ey {w}"]
WAKE_FORMS_EN = ["{w}", "{w}.", "{w}?", "{w}!", "Hey {w}", "Hey, {w}", "Okay {w}"]

# Commands said in the same breath as the name ("Jarvis, abre Chrome") — the detector must fire on the name without
# waiting for a pause, and the command must not be lost.
COMMANDS_ES = [
    "abre Chrome", "¿qué hora es?", "ponme música", "espera, que me he equivocado", "apaga la luz del salón",
    "¿qué tiempo hace mañana?", "pon un temporizador de diez minutos", "cierra Safari", "sube el volumen",
    "¿cuánto es diecisiete por veinticuatro?", "recuérdame llamar a mi madre", "busca vuelos a Londres",
    "para la música", "¿qué tengo hoy en el calendario?", "manda un mensaje a Lucía", "abre Notas",
]
COMMANDS_EN = [
    "open Chrome", "what time is it?", "play some music", "wait, I made a mistake", "turn off the lights",
    "what's the weather tomorrow?", "set a timer for ten minutes", "close Safari", "turn up the volume",
    "what's seventeen times twenty-four?", "remind me to call mom", "stop the music",
]

# --- Negatives ---------------------------------------------------------------------------------------------------

# Words that share sounds with the name. Said alone and inside sentences.
LOOKALIKES_EN = [
    "Travis", "Harvest", "Service", "Jarvik", "Gervais", "Harvey", "Marvin", "Carbs", "Garbage", "Nervous",
    "Chavez", "Dervish", "Starvation", "Charles", "Davis", "Mavis", "Elvis", "Java", "Darvish", "Garvey",
    "Javits", "Carvings", "Jervis Bay", "Jars of", "Car wash", "Arvid",
]
LOOKALIKES_ES = [
    "Javier", "Javi", "Xavier", "jarabe", "jarra", "Chávez", "Harvey", "ya había", "ya habías", "a ver si",
    "jabalí", "yarda", "llave", "Gervasio", "garbanzo", "jarrón", "Marbella", "Yago", "Jaime", "jarabes",
    "hay virus", "ya vimos", "aire libre", "hablarías", "Jávea", "Javea", "Gabi", "carbón", "Arvidas",
]

LOOKALIKE_SENTENCES_ES = [
    "Mi vecino Javier dice que el servicio fue terrible.",
    "Ya había salido el tren cuando llegamos a la estación.",
    "A ver si mañana podemos quedar con Javi y con Xavier.",
    "El jarabe para la tos está en la jarra de la cocina.",
    "Ya habías terminado los deberes antes de cenar, ¿no?",
    "Harvey y Chávez se fueron de vacaciones a Marbella.",
    "Vimos un jabalí cerca del jarrón del jardín.",
    "Gervasio comió garbanzos con su hermano Yago.",
    "Jaime ha comprado una yarda de tela azul.",
    "Hay virus por todas partes en esta época del año.",
    "Ya vimos esa película el sábado pasado en Jávea.",
    "Javier, ¿has visto mis llaves del coche?",
    "Hablarías mejor si no tuvieras tanta prisa, Javi.",
    "Ya había pensado en eso, pero no me convence.",
]
LOOKALIKE_SENTENCES_EN = [
    "My neighbour Travis said the service was terrible.",
    "Harvey and Marvin went to the harvest festival.",
    "Gervais made a joke about the garbage in Davis.",
    "Elvis and Mavis were nervous before the show.",
    "Chavez wrote the service in Java last year.",
    "Darvish pitched well against the Jarvik team.",
    "Put the jars of jam next to the carvings, Charles.",
    "Starvation is a serious problem in many regions.",
]

CONVERSATION_ES = [
    "Oye, ¿has visto dónde he dejado las llaves del coche?",
    "Esta tarde voy a pasar por el supermercado a comprar fruta.",
    "No sé si llegaremos a tiempo, hay muchísimo tráfico en la M-30.",
    "Mañana tenemos reunión a las nueve y media en la oficina.",
    "¿Quieres que pidamos una pizza o prefieres cocinar algo?",
    "Mi hermana viene a cenar el sábado con los niños.",
    "El partido de anoche fue increíble, ganamos en el último minuto.",
    "Tengo que llamar al fontanero porque gotea el grifo del baño.",
    "Hace un frío que pela, ponte el abrigo antes de salir.",
    "¿Te acuerdas de aquel restaurante de Valencia donde comimos paella?",
    "He leído que van a subir otra vez el precio de la luz.",
    "La película empieza a las diez, así que tenemos tiempo de sobra.",
    "Ayer estuve hablando con tu madre y me dijo que vendría en mayo.",
    "No encuentro el cargador del portátil por ninguna parte.",
    "Vamos a dar un paseo por el parque, que hace muy buen día.",
    "El médico me ha dicho que tengo que caminar más.",
    "¿Has terminado ya el informe que nos pidió el jefe?",
    "Me encanta este disco, sobre todo la tercera canción.",
    "Los vecinos de arriba están de obras otra vez.",
    "Creo que deberíamos reservar el hotel cuanto antes.",
    "Pásame la sal, por favor, que a esto le falta un poco.",
    "En las noticias han dicho que mañana va a llover en todo el norte.",
    "Si quieres, te acompaño al aeropuerto el domingo.",
    "Este verano queremos ir a la playa con los amigos de la universidad.",
    "La reunión se ha alargado más de lo previsto, llegaré tarde.",
    "¿Sabes si la farmacia de la esquina abre los domingos?",
    "He dejado la ropa en la lavadora, ¿puedes tenderla luego?",
    "El niño tiene fiebre y no va a ir al colegio mañana.",
    "Estoy aprendiendo a tocar la guitarra, pero me cuesta mucho.",
    "Qué bien huele, ¿qué estás cocinando?",
    "Me han dicho que el nuevo jefe de departamento es muy majo.",
    "A ver, primero hay que encender el ordenador y luego abrir el programa.",
    "No te olvides de sacar la basura antes de acostarte.",
    "¿Cuántos años tiene tu sobrina? Creo que ya va al instituto.",
    "La verdad es que no me apetece nada salir esta noche.",
    "El tren de las ocho siempre llega con retraso.",
    "Hemos quedado en la plaza mayor a las siete y cuarto.",
    "Necesito cambiar las ruedas del coche antes del viaje.",
    "Mi abuela solía contarme historias de cuando era pequeña.",
    "¿Me puedes explicar otra vez cómo funciona esto?",
    "Bueno, vale, pero que sea la última vez.",
    "Llevamos toda la semana esperando a que arreglen la calefacción.",
    "Hoy he visto un documental sobre la vida en el océano.",
    "El presidente ha anunciado nuevas medidas económicas esta mañana.",
    "Y ahora, el tiempo: cielos despejados en casi toda la península.",
    "Bienvenidos a un nuevo episodio de nuestro programa.",
    "Suscríbete al canal y dale a la campanita para no perderte nada.",
    "En el minuto noventa, el delantero marca un golazo impresionante.",
    "Los precios de la vivienda han subido un diez por ciento este año.",
    "Dicen que la serie tiene una segunda temporada todavía mejor.",
    "Perdona, ¿sabes cómo se llega a la estación de autobuses?",
    "Me he dejado el móvil en casa, ¿me dejas el tuyo un momento?",
    "Es que no hay manera de que este ordenador funcione bien.",
    "¿Has probado a reiniciarlo? A veces con eso se arregla.",
    "Vale, pues entonces nos vemos mañana a primera hora.",
    "No sé, igual deberíamos preguntarle a alguien que sepa.",
    "Hay que ver lo rápido que crecen los niños.",
    "El concierto de anoche estuvo genial, la banda sonó de maravilla.",
    "Me voy a la ducha, que en media hora tenemos que salir.",
    "Ojalá mañana haga sol, que tengo ganas de ir a la montaña.",
]
CONVERSATION_EN = [
    "Have you seen where I left the car keys?",
    "I'm going to stop by the supermarket this afternoon to buy some fruit.",
    "I don't think we'll make it on time, the traffic is terrible.",
    "We have a meeting tomorrow at half past nine in the office.",
    "Do you want to order a pizza or would you rather cook something?",
    "My sister is coming over for dinner on Saturday with the kids.",
    "Last night's game was incredible, we scored in the final minute.",
    "I need to call the plumber because the bathroom tap is dripping.",
    "It's freezing outside, put your coat on before you go.",
    "Do you remember that restaurant in Valencia where we had paella?",
    "I read that electricity prices are going up again.",
    "The movie starts at ten, so we have plenty of time.",
    "I can't find my laptop charger anywhere.",
    "Let's go for a walk in the park, it's a lovely day.",
    "Have you finished the report the boss asked for?",
    "I love this album, especially the third song.",
    "The neighbours upstairs are renovating again.",
    "Pass me the salt, please, this needs a little more.",
    "The news said it's going to rain across the north tomorrow.",
    "If you like, I can take you to the airport on Sunday.",
    "This summer we want to go to the beach with our friends from university.",
    "Do you know if the pharmacy on the corner is open on Sundays?",
    "I left the laundry in the washing machine, can you hang it up later?",
    "I'm learning to play the guitar, but it's really hard.",
    "Something smells great, what are you cooking?",
    "Don't forget to take the rubbish out before bed.",
    "To be honest, I don't feel like going out tonight.",
    "The eight o'clock train is always late.",
    "Can you explain again how this works?",
    "Welcome back to another episode of the show.",
    "Don't forget to like and subscribe and hit the notification bell.",
    "And now the weather: clear skies across most of the country.",
    "The prime minister announced new economic measures this morning.",
    "In the ninetieth minute, the striker scores a stunning goal.",
    "House prices have risen ten percent this year.",
    "Excuse me, do you know how to get to the bus station?",
    "I left my phone at home, can I borrow yours for a second?",
    "Have you tried restarting it? Sometimes that fixes it.",
    "Okay, so we'll see each other first thing tomorrow.",
    "It's amazing how fast children grow up.",
    "The concert last night was great, the band sounded amazing.",
    "I'm going to take a shower, we need to leave in half an hour.",
    "I hope it's sunny tomorrow, I really want to go hiking.",
    "Scientists have discovered a new species of frog in the rainforest.",
    "The company reported record profits in the third quarter.",
]

# Things Friday itself says (spoken through the speakers next to the microphone).
FRIDAY_REPLIES_ES = [
    "Abriendo Chrome.", "Son las cinco y cuarto.", "Cuatrocientos ocho.", "Hecho.", "Chrome abierto.",
    "Mañana en Madrid, máxima de dieciocho grados y cielo despejado.", "Temporizador de diez minutos en marcha.",
    "No tengo ningún evento hoy en tu calendario.", "Un momento.", "Te lo recuerdo a las seis.",
    "He encontrado tres vuelos a Londres; el más barato sale a las siete y diez.",
    "La música está en pausa.", "¿Quieres que lo envíe?", "Vale, lo dejo.", "Perdona, no te he entendido.",
    "Tienes una reunión a las nueve y media con el equipo de diseño.",
    "El volumen está al sesenta por ciento.", "Notas abierto.", "Listo, mensaje enviado a Lucía.",
]
FRIDAY_REPLIES_EN = [
    "Opening Chrome.", "It's quarter past five.", "Four hundred and eight.", "Done.", "Chrome is open.",
    "Tomorrow in Madrid, a high of eighteen degrees and clear skies.", "Ten minute timer started.",
    "There's nothing on your calendar today.", "One moment.", "I'll remind you at six.",
    "I found three flights to London; the cheapest leaves at ten past seven.", "The music is paused.",
    "Do you want me to send it?", "Sorry, I didn't catch that.",
]
