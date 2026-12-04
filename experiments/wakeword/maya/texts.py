# Phrase lists for the "Hey Maya" wake word (Phicomm R1 smart speaker, indoors).
# Each positive text maps to a variant group used for per-variant recall.

EN_POS = {
    "hey":       ["Hey Maya.", "Hey Maya!", "Hey, Maya.", "Hey Maya?", "Hey Mah-yah.", "Hey Mya."],
    "hi":        ["Hi Maya.", "Hi Maya!", "Hi, Maya."],
    "hello":     ["Hello Maya.", "Hello, Maya!", "Hello Maya?"],
    "maya maya": ["Maya, Maya.", "Maya Maya!", "Maya. Maya."],
}
# Vietnamese voices (VieNeu, macOS Linh): Vietnamese spellings give a Vietnamese accent, English spellings
# let the Vietnamese voice read English the way a Vietnamese speaker would.
VI_POS = {
    "hey":       ["Hây Mai-a.", "Hê Mai a!", "Hey Maya.", "Hây Maya!"],
    "hi":        ["Hai Mai-a.", "Hi Maya!"],
    "hello":     ["Hé-lô Mai-a.", "Hello Maya.", "Hê lô Maya!"],
    "maya maya": ["Mai-a, Mai-a.", "Maya Maya!"],
}

# Look-alikes: negatives on train voices, the look-alike test on held-out voices.
EN_LOOKALIKE = [
    "Hey mama.", "Hello mama.", "Hey ma.", "Hey mayor.", "Maya.", "Maya!", "Hey Mia.", "Hey Mike.", "Hey man.",
    "Hi mom.", "Hey Maria.", "Hey Mario.", "Hi mama!", "Mama mia!", "My oh my.", "Hey, may I?", "Hey, my eye.",
    "Hello my friend.", "Hey Alexa.", "Hey Siri.", "Okay Google.", "Hey there!", "Hey Jaya.", "Hey Kaya.",
    "Hey Maddie.", "Hello mayor.", "Hi Mike.", "Hey Mila.", "Maya is not here.", "The Mayan temple.",
]
VI_LOOKALIKE = [
    "Mai ơi.", "Mai à.", "Mẹ ơi.", "Má ơi.", "Hây da.", "Mày à.", "Mai mốt.", "Hay quá.", "Hai mai.", "Mai đi.",
    "Ê mày.", "Thôi mà.", "Hây Ma.", "Hê lô Ma-ma.", "Hây ma ma.", "Mai-a.", "May quá.", "Mấy giờ rồi?",
    "Hay vậy à.", "Mai anh về.",
]
# Texts that contain the wake word in a sentence: neither positive nor negative for training.
NOT_NEGATIVE = {"Maya is not here."}
# Steve's real "Hey Maya" / "Hi Maya" through the R1 is transcribed as "Hey, Mia.", "Hey, may I?", "Hey mayor",
# "Hey, man." / "Hi, man." (2026-12-01 recordings): training these as negatives taught the first model to reject him.
NOT_NEGATIVE |= {"Hey Mia.", "Hey, may I?", "Hey, my eye.", "Hey man.", "Hey mayor.", "Hello mayor.", "Mai-a."}

EN_SPEECH = [
    "What's the weather like today?", "Turn off the lights in the kitchen.", "Can you play some music?",
    "I'll be home around seven.", "Did you feed the cat?", "Dinner is ready.", "Where did I put my keys?",
    "The kids are already asleep.", "Let's watch a movie tonight.", "Can you turn the TV down a bit?",
    "I need to call my mom later.", "What time is it?", "Set a timer for ten minutes.", "Is it going to rain?",
    "My phone is almost dead.", "Who wants coffee?", "Close the window, it's cold.", "I'm going to bed.",
    "Tomorrow I have a meeting at nine.", "Do we have any milk left?", "That show was really good.",
    "Can you help me with this?", "The package arrived this morning.", "Let me check my email.",
    "I'm so tired today.", "Please take out the trash.", "What do you want for lunch?",
    "Hey, how was your day?", "Hello, is anyone home?", "Hi, nice to meet you.", "Hey, can you hear me?",
    "My name is Steve.", "Good morning everyone.", "See you later.", "Thank you so much.",
    "In other news tonight, the market fell sharply.", "Stay tuned, we'll be right back after the break.",
    "The weather forecast calls for showers.", "Breaking news from the capital this evening.",
]
VI_SPEECH = [
    "Hôm nay trời nóng quá.", "Tắt đèn phòng khách giùm anh.", "Mở nhạc lên nghe chút đi.", "Tối nay ăn gì vậy em?",
    "Con đi ngủ chưa?", "Mấy giờ rồi em?", "Anh về trễ một chút nha.", "Cho con mèo ăn chưa?",
    "Nhà mình còn sữa không?", "Vặn nhỏ ti vi xuống đi.", "Mai anh có họp lúc chín giờ.", "Điện thoại sắp hết pin rồi.",
    "Đóng cửa sổ lại, lạnh quá.", "Ai uống cà phê không?", "Phim này hay ghê.", "Em đang nấu cơm.",
    "Anh ơi, ra ăn cơm.", "Em ơi, lấy giùm anh cái điện thoại.", "Đi ngủ sớm đi con.", "Sáng nay có ai gọi không?",
    "Bật máy lạnh lên đi.", "Hôm qua em đi đâu vậy?", "Cuối tuần này mình về quê nha.", "Để anh coi lại.",
    "Dạ, em biết rồi.", "Không sao đâu.", "Được rồi, để mai tính.", "Chào buổi sáng.", "Cảm ơn nhiều nha.",
    "Mời quý vị theo dõi bản tin thời sự.", "Sau đây là chương trình dự báo thời tiết.", "Hẹn gặp lại quý vị.",
    "Trận đấu tối nay rất hấp dẫn.", "Giá vàng hôm nay tăng mạnh.",
]
